import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentModeViewModel {
    func activeClaudeWakePressurePresentation() -> ClaudeWakeContextPressure.Presentation? {
        guard let tabID = currentTabID else { return nil }
        if let cached = ui.statusPills.cachedWakePressure(for: tabID) {
            return cached
        }
        let host = runtimeHost
        Task { [weak self] in
            let presentation = await host.w25ClaudeWakePressurePresentation(tabID: tabID)
            guard let self, currentTabID == tabID, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else {
                return
            }
            let previous = ui.statusPills.cachedWakePressure(for: tabID)
            ui.statusPills.cacheWakePressure(presentation, for: tabID)
            if previous != presentation, !isActiveUISyncSuppressed {
                syncRuntimeMetricsUIState()
            }
        }
        return nil
    }

    func syncRuntimeMetricsUIState(
        liveSelectedFileCount: Int? = nil,
        liveSelectionSummary: AgentContextSelectionSummary? = nil
    ) {
        #if DEBUG
            test_syncRuntimeMetricsCallCount += 1
        #endif
        lastStreamingRuntimeMetricsSyncUptime = ProcessInfo.processInfo.systemUptime
        ui.runtimeMetrics.update(
            transcriptSnapshot: activeTranscriptAnalyticsSnapshot,
            codexUsage: contextUsage,
            liveSelectedFileCount: liveSelectedFileCount,
            liveSelectionSummary: liveSelectionSummary,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            claudeWakePressure: activeClaudeWakePressurePresentation()
        )
    }
}
