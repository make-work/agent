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
    func hasReservedRestore(for id: UUID, excluding owner: UUID) -> Bool {
        restoreCoordinator.slots.contains { slot in
            guard slot.entry.workspaceID == id else { return false }
            switch slot.state {
            case .awaitingWindow, .opening: return true
            case let .applying(windowID):
                guard let target = window(withID: windowID), !target.isClosing else { return false }
                return target.workspaceManager.instanceID != owner && target.hasUnfinishedRestoreExecution
            default: return false
            }
        }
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
