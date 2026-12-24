import Foundation
import RepoPromptInstrumentation

@MainActor
final class AgentModeUIFacades {
    let screenUpdates = AgentWindowScreenUpdates()
    let composer = AgentComposerUIStore()
    let statusPills = AgentStatusPillsUIStore()
    let runtimeMetrics = AgentRuntimeMetricsUIStore()
    let contextDrawer = AgentContextDrawerUIStore()
    let sessionSidebar = AgentSessionSidebarUIStore()
    let transcript = AgentTranscriptUIStore()
    let sharedSession = AgentWindowSessionStore()
    let runningSessionTranscript = AgentRunningSessionTranscriptStore()
    let runInteraction = AgentRunInteractionUIStore()

    init(perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) {
        composer.screenUpdates = screenUpdates
        statusPills.screenUpdates = screenUpdates
        sessionSidebar.screenUpdates = screenUpdates
        transcript.screenUpdates = screenUpdates
        runInteraction.screenUpdates = screenUpdates
        runtimeMetrics.runtimeVM.screenUpdates = screenUpdates
        composer.perfRecorder = perfRecorder
        statusPills.perfRecorder = perfRecorder
        runtimeMetrics.perfRecorder = perfRecorder
        sessionSidebar.perfRecorder = perfRecorder
        transcript.perfRecorder = perfRecorder
        runInteraction.perfRecorder = perfRecorder
    }
}
