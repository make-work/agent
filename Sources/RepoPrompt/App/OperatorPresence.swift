import AppKit
import Combine
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
final class WindowOperatorPresence: ObservableObject {
    struct Target: Equatable {
        let windowID: Int
        let workspaceID, tabID, sessionID, bindingGeneration: UUID
        let presentationGeneration: UInt64
    }

    @MainActor
    final class Index {
        fileprivate var windows: [UUID: Set<Int>] = [:]

        func uniqueWindow(for sessionID: UUID) -> Int? {
            guard let ids = windows[sessionID], ids.count == 1 else { return nil }
            return ids.first
        }
    }

    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: SettingKeys.agentModeOperatorPresenceEnabled)
    }

    static func lookup(sessionID: UUID) -> WindowOperatorPresence? {
        guard enabled, let id = WindowStatesManager.shared.operatorPresenceIndex.uniqueWindow(for: sessionID),
              let presence = lookup(windowID: id), presence.target?.sessionID == sessionID else { return nil }
        return presence
    }

    static func lookup(windowID: Int) -> WindowOperatorPresence? {
        guard enabled, let window = WindowStatesManager.shared.indexedRegisteredWindow(withID: windowID),
              let pane = window.operatorPresence.pane, pane == window.agentModeViewModel.ui.transcript.snapshot.paneTarget,
              window.displaysOperatorPane(pane) else { return nil }
        return window.operatorPresence
    }

    static func failure(sessionID: UUID?, windowID: Int?) -> String {
        guard enabled else { return "disabled" }
        let manager = WindowStatesManager.shared
        if let sessionID {
            return (manager.operatorPresenceIndex.windows[sessionID]?.count ?? 0) > 1 ? "ambiguous" : "not_displayed"
        }
        guard let windowID, let window = manager.indexedRegisteredWindow(withID: windowID) else { return "not_found" }
        guard let native = window.nsWindow else { return "detached" }
        return native.isMiniaturized ? "minimized" : "not_displayed"
    }

    private let index: Index
    private var display: (windowID: Int, sessionID: UUID)?
    private(set) weak var viewModel: AgentModeViewModel?
    fileprivate var pane: AgentTranscriptPaneTarget?
    @Published private(set) var target: Target?
    private(set) var generation: UInt64 = 0
    private let now: () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var expiry: Task<Void, Never>?
    @Published private var deadline: ContinuousClock.Instant?
    var state: String {
        if let deadline, now() < deadline { "here" } else { "away" }
    }

    init(
        index: Index,
        viewModel: AgentModeViewModel? = nil,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) }
    ) {
        self.index = index
        self.viewModel = viewModel
        self.now = now
        self.sleep = sleep
    }

    deinit { expiry?.cancel() }

    func clear() {
        guard let display else { return }
        index.windows[display.sessionID]?.remove(display.windowID)
        if index.windows[display.sessionID]?.isEmpty == true { index.windows[display.sessionID] = nil }
        self.display = nil
        pane = nil
        target = nil
        setHere(false)
    }

    /// Shared transcript readers count toward ambiguity but do not acquire a writable target.
    func indexDisplay(windowID: Int, sessionID: UUID) {
        clear()
        display = (windowID, sessionID)
        index.windows[sessionID, default: []].insert(windowID)
    }

    func install(windowID: Int, pane: AgentTranscriptPaneTarget) {
        guard self.pane != pane else { return }
        guard let scope = pane.scope, let workspaceID = scope.owner.workspaceID, let binding = scope.binding,
              binding.workspaceID == workspaceID, binding.tabID == pane.tabID
        else { clear()
            return
        }
        indexDisplay(windowID: windowID, sessionID: binding.sessionID)
        generation &+= 1
        self.pane = pane
        target = Target(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: binding.tabID,
            sessionID: binding.sessionID,
            bindingGeneration: binding.generation,
            presentationGeneration: generation
        )
    }

    func miniaturizationChanged(_ name: Notification.Name, redisplay: () -> Void) {
        if name == NSWindow.didMiniaturizeNotification { clear() }
        if name == NSWindow.didDeminiaturizeNotification { redisplay() }
    }

    /// A key-window notification alone is not evidence of user input (e.g. URL or MCP reveal).
    static func isUserFocus(_ event: NSEvent?, windowNumber: Int) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return event.windowNumber == windowNumber
        case .keyDown:
            // Cycle Windows (⌘` / ⇧⌘`) originates in the previously focused window.
            return event.windowNumber > 0 && event.windowNumber != windowNumber
                && event.modifierFlags.intersection([.command, .option, .control]) == .command
                && (event.charactersIgnoringModifiers == "`" || event.charactersIgnoringModifiers == "~")
        default: return false
        }
    }

    func focusGained(userInitiated: Bool, autoHere: Bool, restoring: Bool, navigating: Bool) {
        guard userInitiated, autoHere, !restoring, !navigating, target != nil else { return }
        renewHere()
    }

    /// A claim can still be blocked or withdrawn. Never let its eventual result override a later Away.
    func composerFinished(_ result: AgentModeViewModel.UserTurnSubmissionResult, manualGeneration: UInt64?) {
        guard result == .submitted, generation == manualGeneration else { return }
        setHere(true)
    }

    func setHere(_ here: Bool) {
        generation &+= 1
        if here { return refreshHereDeadline() }
        expiry?.cancel()
        expiry = nil
        deadline = nil
    }

    /// Focus and repeated Announce must not invalidate an already reserved launch.
    func renewHere() {
        if state == "here" { refreshHereDeadline() } else { setHere(true) }
    }

    private func refreshHereDeadline() {
        guard target != nil else { return }
        expiry?.cancel()
        let end = now().advanced(by: .seconds(25 * 60))
        deadline = end
        expiry = Task { [weak self, sleep, generation] in
            do { try await sleep(end) } catch { return }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            setHere(false)
        }
    }
}

extension WindowState {
    fileprivate func displaysOperatorPane(_ pane: AgentTranscriptPaneTarget) -> Bool {
        guard !isClosing, nsWindow?.isMiniaturized == false, agentModeViewModel.isAgentModeActive,
              pane.sessionActivationGeneration == agentModeViewModel.sessionActivationGeneration,
              let scope = pane.scope, pane.owner == .owner(scope.owner), scope.owner.workspaceID == workspaceManager.activeWorkspaceID,
              let tabID = pane.tabID, tabID == promptManager.activeComposeTabID,
              let session = agentModeViewModel.sessions[tabID] else { return false }
        return agentModeViewModel.transcriptPresentationScope(for: session) == scope
    }

    func refreshOperatorPresence(_ incoming: AgentTranscriptPaneTarget? = nil) {
        let shared = agentModeViewModel.ui.sharedSession
        refreshOperatorPresence(incoming, readOnly: shared.readOnly, current: shared.current)
    }

    func refreshOperatorPresence(
        _ incoming: AgentTranscriptPaneTarget? = nil,
        readOnly: (tabID: UUID, transcript: AgentRunningSessionTranscript?)?,
        current: AgentWindowSessionProjection?
    ) {
        guard WindowOperatorPresence.enabled, !isClosing, nsWindow?.isMiniaturized == false, agentModeViewModel.isAgentModeActive,
              let tabID = promptManager.activeComposeTabID
        else { operatorPresence.clear()
            return
        }
        if readOnly?.tabID == tabID || current?.tabID == tabID {
            let transcript = readOnly?.tabID == tabID ? readOnly?.transcript : current?.transcript
            guard let writer = transcript?.writerIdentity, writer.workspaceID == workspaceManager.activeWorkspaceID else { operatorPresence.clear()
                return
            }
            operatorPresence.indexDisplay(windowID: windowID, sessionID: writer.sessionID)
            return
        }
        let pane = incoming ?? agentModeViewModel.ui.transcript.snapshot.paneTarget
        guard displaysOperatorPane(pane) else { operatorPresence.clear()
            return
        }
        operatorPresence.install(windowID: windowID, pane: pane)
    }

    func operatorPresenceFocusGained(userInitiated: Bool) {
        guard nsWindow?.isKeyWindow == true, WindowOperatorPresence.lookup(windowID: windowID) === operatorPresence else { return }
        operatorPresence.focusGained(
            userInitiated: userInitiated,
            autoHere: UserDefaults.standard.bool(forKey: SettingKeys.agentModeOperatorPresenceAutoHereOnFocus),
            restoring: hasUnfinishedRestoreExecution || windowStatesManager?.restoreCoordinator.isRestoreInProgress == true,
            navigating: isProcessingCommandQueue || workspaceManager.isSwitchingWorkspace
        )
    }
}
