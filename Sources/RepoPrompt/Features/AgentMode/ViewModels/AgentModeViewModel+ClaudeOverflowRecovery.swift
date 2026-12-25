import Foundation

extension AgentModeViewModel {
    /// Prepare the next *user* message to start a new provider conversation. This action sends nothing.
    func continueFreshAfterClaudeOverflow(tabID: UUID, expectedHoldID: UUID) async -> Bool {
        await handoffRuntime.continueFreshAfterClaudeOverflow(
            tabID: tabID,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator
        )
    }

    func continueFreshAfterClaudeOverflow(_ session: TabSession, expectedHoldID: UUID) async -> Bool {
        await handoffRuntime.continueFreshAfterClaudeOverflow(
            session,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator
        )
    }
}
