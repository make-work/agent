import Foundation

@MainActor
extension AgentModeViewModel {
    func isCodexHookApprovalStrictModeEnabled() -> Bool {
        AgentSessionRuntimeHost.w25IsCodexHookApprovalStrictModeEnabled(
            workspaceID: currentTabID.flatMap { sessionDirectory.entry(scopeID: runtimeSessionStore.id, tabID: $0)?.workspaceID }
        )
    }

    func codexRememberedApprovalAllowed(for tabID: UUID?) -> Bool {
        tabID.flatMap { w25_tabSessionSnapshotsByTabID[$0] }?.codexComputerUseEnabled != true
    }
}
