import Foundation
import RepoPromptDomainRuntime

/// The checkout a chat works in.
package struct AgentSessionCheckout: Sendable {
    package var state: AgentSessionWorktreeBindingState = .unhydrated
    /// Changes with the state, so that switching away and back is noticed too.
    package var generation: UInt64 = 0
    var workspaceID: UUID?
}

package extension AgentSessionRuntimeStore {
    /// Can be read from any thread. A chat that isn't loaded is `unhydrated` until `loadCheckout`.
    nonisolated func checkout(of sessionID: UUID, in workspaceID: UUID) -> AgentSessionCheckout {
        var checkout = checkouts.withLock { $0[sessionID] } ?? .init()
        if checkout.workspaceID.map({ $0 != workspaceID }) == true { checkout.state = .unavailable }
        return checkout
    }

    /// Asks the chat itself, or reads its saved file when it isn't loaded. The file is read once:
    /// only a loaded chat changes its checkout, and that publishes the change.
    nonisolated func loadCheckout(
        of sessionID: UUID, in workspaceID: UUID, saved: @Sendable () async throws -> [AgentSessionWorktreeBinding]?
    ) async -> AgentSessionCheckout {
        let known = checkout(of: sessionID, in: workspaceID)
        if case .hydrated = known.state { return known }
        await publishCheckout(of: sessionID)
        let before = checkout(of: sessionID, in: workspaceID)
        guard before.state == .unhydrated, let bindings = try? await saved() else { return before }
        // The chat may have been loaded or changed while its file was read.
        replaceCheckout(of: sessionID, with: .hydrated(bindings), in: workspaceID, ifStill: before.generation)
        return checkout(of: sessionID, in: workspaceID)
    }

    internal func publishCheckout(of sessionID: UUID) {
        switch resolveWriter(sessionID: sessionID) {
        case let .unique(writer):
            let session = writer.session
            let state: AgentSessionWorktreeBindingState = if session.worktreeBindingTransitionInProgress {
                .unavailable
            } else {
                session.hasLoadedPersistedState ? .hydrated(session.worktreeBindings) : .unhydrated
            }
            replaceCheckout(of: sessionID, with: state, in: writer.identity.workspaceID)
        case .unavailable(.absent):
            replaceCheckout(of: sessionID, with: .unhydrated, in: nil)
        case .unavailable, .conflicting:
            replaceCheckout(of: sessionID, with: .unavailable, in: nil)
        }
    }

    private nonisolated func replaceCheckout(
        of sessionID: UUID, with state: AgentSessionWorktreeBindingState, in workspaceID: UUID?, ifStill generation: UInt64? = nil
    ) {
        checkouts.withLock { checkouts in
            let old = checkouts[sessionID] ?? .init()
            guard old.state != state || old.workspaceID != workspaceID, generation.map({ $0 == old.generation }) ?? true else { return }
            checkouts[sessionID] = .init(state: state, generation: old.generation &+ 1, workspaceID: workspaceID)
        }
    }
}
