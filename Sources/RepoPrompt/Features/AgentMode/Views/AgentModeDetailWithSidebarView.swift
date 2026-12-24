import RepoPromptWorkspaceContext
import SwiftUI

struct AgentModeDetailWithSidebarView: View {
    let agentModeVM: AgentModeViewModel
    let runtimeVM: AgentRuntimeSidebarViewModel
    let statusPillsUI: AgentStatusPillsUIStore
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    #if DEBUG
        let stressHarness: AgentChatStressHarness?
    #endif
    let windowID: Int
    let currentTabID: UUID?
    let codexManagedLoginAction: CodexManagedLoginAction

    @State private var isContextBuilderQuestionPresented = false

    var body: some View {
        chatDetail
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if DEBUG
            .overlay(alignment: .topTrailing) {
                if let stressHarness, stressHarness.configuration.showOverlay {
                    AgentChatStressHarnessPanel(harness: stressHarness, currentTabID: currentTabID)
                        .padding(.top, 14)
                        .padding(.trailing, 14)
                }
            }
            .onDisappear { stressHarness?.pause() }
        #endif
            .onAppear { synchronizePresentedTab(currentTabID) }
            .onReceive(contextBuilderAgentVM.$pendingAskUser) { _ in
                syncContextBuilderQuestionPresentation()
            }
            .onReceive(promptManager.fileManager.$selectionStateRevision.removeDuplicates()) { _ in
                syncRuntimeMetricsSelectionCountFromActiveUIIfCurrent()
            }
            .onReceive(selectionCoordinator.changes) { change in
                syncRuntimeMetricsSelectionCount(from: change)
            }
            .onChange(of: currentTabID) { _, tabID in
                synchronizePresentedTab(tabID)
            }
    }

    private var chatDetail: some View {
        #if DEBUG
            AgentModeChatDetailView(
                agentModeVM: agentModeVM,
                transcriptUI: agentModeVM.ui.transcript,
                runInteractionUI: agentModeVM.ui.runInteraction,
                statusPillsUI: statusPillsUI,
                contextBuilderAgentVM: contextBuilderAgentVM,
                isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                oracleViewModel: oracleViewModel,
                promptManager: promptManager,
                workspaceSearchService: workspaceSearchService,
                selectionCoordinator: selectionCoordinator,
                stressHarness: stressHarness,
                runtimeVM: runtimeVM,
                windowID: windowID,
                currentTabID: currentTabID,
                codexManagedLoginAction: codexManagedLoginAction
            )
        #else
            AgentModeChatDetailView(
                agentModeVM: agentModeVM,
                transcriptUI: agentModeVM.ui.transcript,
                runInteractionUI: agentModeVM.ui.runInteraction,
                statusPillsUI: statusPillsUI,
                contextBuilderAgentVM: contextBuilderAgentVM,
                isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                oracleViewModel: oracleViewModel,
                promptManager: promptManager,
                workspaceSearchService: workspaceSearchService,
                selectionCoordinator: selectionCoordinator,
                runtimeVM: runtimeVM,
                windowID: windowID,
                currentTabID: currentTabID,
                codexManagedLoginAction: codexManagedLoginAction
            )
        #endif
    }

    private func synchronizePresentedTab(_ tabID: UUID?) {
        syncContextBuilderQuestionPresentation()
        agentModeVM.syncComposerUIState(tabID: tabID)
        agentModeVM.syncTranscriptUIState()
        agentModeVM.syncRunInteractionUIState()
        agentModeVM.ui.statusPills.update(agentModeVM.makeStatusPillsSnapshot())
        syncRuntimeMetricsSelectionCount()
        #if DEBUG
            stressHarness?.bootstrapIfNeeded(currentTabID: tabID)
        #endif
    }

    private func syncContextBuilderQuestionPresentation() {
        isContextBuilderQuestionPresented = contextBuilderAgentVM.pendingAskUser(for: currentTabID) != nil
    }

    private var runtimeMetricsTargetTabID: UUID? {
        currentTabID ?? promptManager.activeComposeTabID
    }

    private func syncRuntimeMetricsSelectionCount() {
        guard let targetTabID = runtimeMetricsTargetTabID,
              let snapshot = selectionCoordinator.selectionSnapshot(for: targetTabID, flushPendingUIIfActive: true)
        else {
            agentModeVM.syncRuntimeMetricsUIState(liveSelectedFileCount: nil, liveSelectionSummary: nil)
            return
        }
        syncRuntimeMetricsSelectionCount(selection: snapshot.selection)
    }

    private func syncRuntimeMetricsSelectionCountFromActiveUIIfCurrent() {
        guard runtimeMetricsTargetTabID == selectionCoordinator.activeTabID() else { return }
        syncRuntimeMetricsSelectionCount()
    }

    private func syncRuntimeMetricsSelectionCount(from change: WorkspaceSelectionCoordinator.Change) {
        guard change.tabID == runtimeMetricsTargetTabID else { return }
        syncRuntimeMetricsSelectionCount(selection: change.selection)
    }

    private func syncRuntimeMetricsSelectionCount(selection: StoredSelection) {
        let summary = AgentContextExportResolver.selectionSummary(for: selection)
        agentModeVM.syncRuntimeMetricsUIState(
            liveSelectedFileCount: summary.totalExplicitFileCount,
            liveSelectionSummary: summary
        )
    }
}
