import Foundation

extension AgentModeViewModel {
    /// Prepare the next *user* message to start a new provider conversation. This action sends nothing.
    func continueFreshAfterClaudeOverflow(tabID: UUID, expectedHoldID: UUID) async -> Bool {
        await runtimeHost.w25_continueFreshAfterClaudeOverflow(
            tabID: tabID,
            expectedHoldID: expectedHoldID
        )
    }

    func continueFreshAfterClaudeOverflow(_ session: TabSession, expectedHoldID: UUID) async -> Bool {
        await runtimeHost.w25_continueFreshAfterClaudeOverflow(
            session,
            expectedHoldID: expectedHoldID
        )
    }
}
