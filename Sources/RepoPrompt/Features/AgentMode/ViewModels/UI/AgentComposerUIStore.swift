import Combine
import Foundation
import RepoPromptInstrumentation

@MainActor
final class AgentComposerUIStore: ObservableObject {
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    var screenUpdates = AgentWindowScreenUpdates()
    /// Declared here so that `@Published` doesn't redraw by itself; its own publishers stay immediate.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    @Published private(set) var props: AgentComposerProps
    @Published private(set) var revision: UInt64 = 0
    /// Presentation only: admission continues to belong to activeComposerSubmitAttempt.
    @Published var isConfiguring = false {
        willSet { objectWillChange.send() }
    }

    @Published var pendingSubmissions: [UUID: AgentComposerPendingSubmission] = [:] {
        willSet { objectWillChange.send() }
    }

    /// Reserve the editor snapshot synchronously, before Queue or Return hops to the session actor.
    var pendingQueueRestorationSequence: [UUID: UInt64] = [:] {
        willSet { objectWillChange.send() }
    }

    /// Asks this tab's composer to take keyboard focus.
    let focusRequests = PassthroughSubject<UUID, Never>()

    init(props: AgentComposerProps = .empty) {
        self.props = props
    }

    func hasPendingSubmission(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return pendingSubmissions.values.contains { $0.sourceTabID == tabID || $0.destinationTabID == tabID }
    }

    func update(_ nextProps: AgentComposerProps) {
        guard props != nextProps else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("composer", published: false)
            #endif
            return
        }
        screenUpdates.redraw(objectWillChange)
        props = nextProps
        revision &+= 1
        #if DEBUG
            perfRecorder.recordStoreUpdate("composer", published: true, details: ["revision": String(revision)])
        #endif
    }
}
