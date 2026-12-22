import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// A project whose agents stay loaded while no window shows it.
struct BackgroundProject: Equatable, Identifiable {
    /// The workspace ID.
    let id: UUID
    let name: String
    let isRunning: Bool

    var menuTitle: String {
        isRunning ? "\(name) (Running)" : name
    }
}

extension WindowStatesManager {
    /// Projects with a retained agent host and no open window, most recently shown first.
    ///
    /// Derived from the retained hosts and the open scenes, so there is no list to keep in step.
    /// - Parameter closing: A window to treat as already closed.
    func backgroundProjects(closing: WindowState? = nil) -> [BackgroundProject] {
        guard !isTerminating else { return [] }
        var shown: Set<UUID> = []
        for scene in sceneHosts where !scene.isClosing {
            if let window = scene.readyState {
                if window !== closing, let id = window.workspaceManager.activeWorkspaceID { shown.insert(id) }
            } else if let id = scene.savedEntry?.workspaceID {
                shown.insert(id)
            }
        }
        // Several hosts can serve one project, for example a window's host and an agent-started one.
        var found: [UUID: (project: BackgroundProject, lastPresentedAt: Date)] = [:]
        for host in agentRuntimeStore.retainedExecutionHosts {
            guard host.route.identity.kind == .independent, !host.route.isClosing, !host.scope.isRetiring,
                  let activation = host.workspaceActivation, activation.owns(scope: host.scope, route: host.route),
                  let workspaceID = activation.key.owner.workspaceID, !shown.contains(workspaceID)
            else { continue }
            let metadata = activation.workspaceLease?.snapshot.document.metadata
            // An ephemeral workspace cannot be reopened, so there would be nothing to return to.
            guard metadata?.isEphemeral != true else { continue }
            // An unused tab has no saved session. It is not a reason to keep the app running.
            let sessions = host.scope.sessions.values.filter { $0.activeAgentSessionID != nil }
            guard !sessions.isEmpty else { continue }
            let earlier = found[workspaceID]
            found[workspaceID] = (
                BackgroundProject(
                    id: workspaceID,
                    name: activation.oversightWorkspaceName ?? metadata?.name ?? "Untitled Project",
                    isRunning: earlier?.project.isRunning == true || sessions.contains { $0.runState.isActive }
                ),
                max(earlier?.lastPresentedAt ?? .distantPast, host.lastPresentedAt ?? .distantPast)
            )
        }
        return found.values.sorted {
            $0.lastPresentedAt == $1.lastPresentedAt
                ? $0.project.name.localizedStandardCompare($1.project.name) == .orderedAscending
                : $0.lastPresentedAt > $1.lastPresentedAt
        }.map(\.project)
    }
}

/// Observable list for the Window menu, and the one path that brings a background project back.
/// Owned by the app delegate, which hands it to the menus.
@MainActor
final class BackgroundProjects: ObservableObject {
    static let menuTitle = "Background Projects"

    @Published private(set) var projects: [BackgroundProject]
    private let manager: WindowStatesManager
    private let openWorkspace: @MainActor (UUID) async -> Bool
    private let openEmptyWindow: @MainActor () -> Void
    private var reopening: Set<UUID> = []
    private var observation: AnyCancellable?

    init(
        manager: WindowStatesManager,
        openWorkspace: @escaping @MainActor (UUID) async -> Bool = { await AppDeepLinkRouter.shared.openWorkspace($0) },
        openEmptyWindow: @escaping @MainActor () -> Void = {
            // The user only needs some window here, so one already on its way is enough.
            guard !AppWindowOpener.shared.isOpeningMainWindow else { return }
            AppWindowOpener.shared.requestEmptyMainWindow()
        }
    ) {
        self.manager = manager
        self.openWorkspace = openWorkspace
        self.openEmptyWindow = openEmptyWindow
        projects = manager.backgroundProjects()
        // Windows opening or closing, a window switching workspace, and agent sessions changing.
        observation = manager.objectWillChange.map { _ in () }
            .merge(with: NotificationCenter.default.publisher(for: .repoPromptWindowInstanceNumberDidChange).map { _ in () })
            .merge(with: manager.agentRuntimeStore.writerRunStateChanges.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    private func refresh() {
        let current = manager.backgroundProjects()
        if projects != current { projects = current }
    }

    /// Opens a window on the project. The window adopts the loaded host, so agents keep their state.
    @discardableResult
    func reopen(_ workspaceID: UUID) -> Task<Void, Never>? {
        guard !manager.isTerminating, reopening.insert(workspaceID).inserted else { return nil }
        return Task {
            let opened = await openWorkspace(workspaceID)
            reopening.remove(workspaceID)
            guard !opened, !manager.isTerminating else { return }
            // The workspace may be unreadable or deleted. Never leave the user without a window; one
            // the failed attempt opened and is discarding does not count.
            let hasWindow = manager.sceneHosts.contains { !$0.isClosing && $0.readyState?.unusedNavigationRequest == nil }
            if !hasWindow { openEmptyWindow() }
        }
    }

    /// A Dock click with no workspace window. Restoring windows and an earlier click already
    /// have one on the way.
    @discardableResult
    func reopenFromDock() -> Task<Void, Never>? {
        guard !manager.isTerminating, manager.routingInventoryComplete, manager.routingSceneCount == 0,
              reopening.isEmpty else { return nil }
        guard let latest = manager.backgroundProjects().first else {
            openEmptyWindow()
            return nil
        }
        return reopen(latest.id)
    }
}
