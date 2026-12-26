import Foundation

/// Serialize explicit opens by destination until the window has settled.
/// Each waiter rechecks the live destination after the preceding switch.
@MainActor
final class WorkspaceWindowNavigation {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var queues: [UUID: [Waiter]] = [:]

    func beginIfIdle(_ workspaceID: UUID) -> Bool {
        guard !Task.isCancelled, queues[workspaceID] == nil else { return false }
        queues[workspaceID] = []
        return true
    }

    func begin(_ workspaceID: UUID) async -> Bool {
        if beginIfIdle(workspaceID) { return true }
        guard !Task.isCancelled else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queues[workspaceID]?.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(id, for: workspaceID) }
        }
    }

    private func cancel(_ id: UUID, for workspaceID: UUID) {
        guard let index = queues[workspaceID]?.firstIndex(where: { $0.id == id }) else { return }
        queues[workspaceID]?.remove(at: index).continuation.resume(returning: false)
    }

    func end(_ workspaceID: UUID) {
        if queues[workspaceID]?.isEmpty == false {
            queues[workspaceID]?.removeFirst().continuation.resume(returning: true)
        } else {
            queues[workspaceID] = nil
        }
    }
}

extension WindowStatesManager {
    func hasReservedRestore(for id: UUID, excluding owner: UUID, pendingOpen: Bool) -> Bool {
        // A returning native scene can claim a failed slot while an explicit open
        // is still waiting for a window. Its caller will join the returned scene.
        if let slot = restoreCoordinator.slots.first(where: { $0.entry.workspaceID == id }) {
            switch slot.state {
            case .awaitingWindow, .opening: return true
            case let .applying(windowID):
                if let target = window(withID: windowID), !target.isClosing, target.hasUnfinishedRestoreExecution {
                    return target.workspaceManager.instanceID != owner
                }
            default: break
            }
        }
        return pendingOpen
    }

    /// Restore dispatch itself never joins this queue. Only outer routes acquire it.
    func beginWorkspaceOpen(_ id: UUID) async -> Bool {
        guard await workspaceNavigation.begin(id) else { return false }
        await waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        guard !isTerminating, !Task.isCancelled else {
            workspaceNavigation.end(id)
            return false
        }
        return true
    }
}

extension WorkspaceManagerViewModel {
    var windowOpenCoordinator: WindowStatesManager? {
        guard let manager = resolvedWindowRegistry as? WindowStatesManager,
              manager.workspaceActivityCoordinator === workspaceActivityCoordinator else { return nil }
        return manager
    }
}
