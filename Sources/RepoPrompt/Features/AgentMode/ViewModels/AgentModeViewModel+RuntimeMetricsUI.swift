import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentModeViewModel {
    func activeClaudeWakePressurePresentation() -> ClaudeWakeContextPressure.Presentation? {
        activeSession.flatMap { .init(session: $0) }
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
