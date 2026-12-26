import Combine
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

/// Agent Mode view - a chat-style interface for long-running agent interactions
/// with per-tab session management, markdown message rendering, and tool call display
struct AgentModeView: View {
    /// Not observed, like the two models below: every publish would re-run this view, its sidebar and its chat.
    let windowState: WindowState
    let agentModeVM: AgentModeViewModel
    let promptManager: PromptViewModel
    /// `rootsSidebarStore` publishes the active workspace's changes.
    private let workspaceManager: WorkspaceManagerViewModel

    @ObservedObject private var sharedSession: AgentWindowSessionStore
    @StateObject private var navigationController: AgentModeNavigationController
    @StateObject private var rootsSidebarStore: AgentWorkspaceRootsSidebarStore
    @ObservedObject private var fontScale = FontScaleManager.shared

    /// The only prompt value this view shows.
    @State private var currentTabID: UUID?

    private var hasNoActiveWorkspace: Bool {
        workspaceManager.activeWorkspace == nil
    }

    init(
        windowState: WindowState,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) {
        self.windowState = windowState
        self.agentModeVM = agentModeVM
        self.promptManager = promptManager
        workspaceManager = windowState.workspaceManager

        _currentTabID = State(initialValue: promptManager.activeComposeTabID)
        _sharedSession = ObservedObject(wrappedValue: agentModeVM.ui.sharedSession)
        _navigationController = StateObject(wrappedValue: AgentModeNavigationController())
        _rootsSidebarStore = StateObject(wrappedValue: AgentWorkspaceRootsSidebarStore(
            roots: { windowState.workspaceFileContextStore.shownRoots },
            rootChanges: windowState.workspaceFilesViewModel.shownRootsPublisher
                .map { _ in () }
                .receive(on: DispatchQueue.main)
                .eraseToAnyPublisher(),
            gitContextLookup: { promptManager.gitViewModel.gitWorktreeContext(forStandardizedRootPath: $0) },
            gitContextChanges: promptManager.gitViewModel.gitWorktreeContextChanges,
            workspaceManager: windowState.workspaceManager,
            windowID: windowState.windowID
        ))
    }

    var body: some View {
        content
            .environment(\.agentSessionLinkPresentationVM, agentModeVM)
            .onReceive(promptManager.$activeComposeTabID.removeDuplicates()) { currentTabID = $0 }
    }

    private var content: some View {
        GeometryReader { proxy in
            let fontPreset = fontScale.preset
            let sidebarMinWidth = AgentSidebarSizing.minWidth(for: fontPreset)
            let sidebarMaxWidth = AgentSidebarSizing.resolvedMaxWidth(for: proxy.size.width, preset: fontPreset)
            let sidebarIdealWidth = AgentSidebarSizing.resolvedIdealWidth(for: proxy.size.width, preset: fontPreset)

            NavigationSplitView(
                columnVisibility: $navigationController.columnVisibility,
                preferredCompactColumn: $navigationController.preferredColumn
            ) {
                // Sidebar column: Sessions list
                AgentModeSessionsSidebarView(
                    rootsStore: rootsSidebarStore,
                    agentModeVM: agentModeVM,
                    sidebarUI: agentModeVM.ui.sessionSidebar,
                    promptManager: promptManager,
                    currentTabID: currentTabID,
                    onManageWorkspaces: {
                        NotificationCenter.default.post(
                            name: .showManageWorkspacesTab,
                            object: nil,
                            userInfo: ["windowID": windowState.windowID]
                        )
                    },
                    onNewSession: {
                        navigationController.requestNewSession(agentModeVM: agentModeVM)
                    }
                )
                .tracingAgentColumn(.sidebar, in: windowState)
                .navigationSplitViewColumnWidth(
                    min: sidebarMinWidth,
                    ideal: sidebarIdealWidth,
                    max: sidebarMaxWidth
                )
            } detail: {
                if let tabID = sharedSession.unavailableTabID, tabID == currentTabID {
                    ContentUnavailableView("Session unavailable", systemImage: "text.bubble")
                        .tracingAgentColumn(.unavailable, in: windowState)
                } else if let projection = sharedSession.current, projection.tabID == currentTabID {
                    AgentSharedSessionView(
                        projection: projection, transcript: projection.transcript, windowID: windowState.windowID, draft: projection.draft
                    )
                    .tracingAgentColumn(.sharedReader, in: windowState)
                    .id(projection.id)
                } else {
                    #if DEBUG
                        AgentModeDetailWithSidebarView(
                            agentModeVM: agentModeVM,
                            runtimeVM: agentModeVM.ui.runtimeMetrics.runtimeVM,
                            statusPillsUI: agentModeVM.ui.statusPills,
                            contextBuilderAgentVM: windowState.contextBuilderAgentViewModel,
                            oracleViewModel: windowState.oracleViewModel,
                            promptManager: promptManager,
                            workspaceSearchService: windowState.workspaceSearchService,
                            selectionCoordinator: windowState.selectionCoordinator,
                            stressHarness: windowState.agentChatStressHarness,
                            windowID: windowState.windowID,
                            currentTabID: currentTabID,
                            codexManagedLoginAction: codexManagedLoginAction
                        )
                        .tracingAgentColumn(.detail, in: windowState)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #else
                        AgentModeDetailWithSidebarView(
                            agentModeVM: agentModeVM,
                            runtimeVM: agentModeVM.ui.runtimeMetrics.runtimeVM,
                            statusPillsUI: agentModeVM.ui.statusPills,
                            contextBuilderAgentVM: windowState.contextBuilderAgentViewModel,
                            oracleViewModel: windowState.oracleViewModel,
                            promptManager: promptManager,
                            workspaceSearchService: windowState.workspaceSearchService,
                            selectionCoordinator: windowState.selectionCoordinator,
                            windowID: windowState.windowID,
                            currentTabID: currentTabID,
                            codexManagedLoginAction: codexManagedLoginAction
                        )
                        .tracingAgentColumn(.detail, in: windowState)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            navigationController.onAppear(
                isEmptyWorkspace: hasNoActiveWorkspace,
                windowState: windowState,
                agentModeVM: agentModeVM
            )
        }
        .onDisappear {
            navigationController.onDisappear(windowState: windowState, agentModeVM: agentModeVM)
        }
        .onChange(of: navigationController.columnVisibility, initial: true) { _, visibility in
            windowState.setAgentSidebarCollapsed(visibility == .detailOnly)
        }
        .onChange(of: rootsSidebarStore.isExitDisabled) { _, isEmpty in
            navigationController.onWorkspaceModeChanged(
                isEmptyWorkspace: isEmpty,
                windowState: windowState,
                agentModeVM: agentModeVM
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .toggleRepoPromptNavigationSidebar)
        ) { note in
            if let id = note.userInfo?["windowID"] as? Int,
               id == windowState.windowID,
               !hasNoActiveWorkspace
            {
                toggleAgentSessionSidebar()
            }
        }
    }

    private func toggleAgentSessionSidebar() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if navigationController.columnVisibility == .detailOnly {
                navigationController.columnVisibility = .all
            } else {
                navigationController.columnVisibility = .detailOnly
            }
        }
    }

    private var codexManagedLoginAction: CodexManagedLoginAction {
        CodexManagedLoginAction(
            ownerID: ObjectIdentifier(windowState.apiSettingsViewModel),
            browser: { openURL in
                try await windowState.apiSettingsViewModel.startCodexManagedChatgptLogin(openURL: openURL)
            },
            deviceCode: { presentDeviceCode in
                try await windowState.apiSettingsViewModel.startCodexManagedChatgptDeviceCodeLogin(
                    presentDeviceCode: presentDeviceCode
                )
            }
        )
    }
}

extension View {
    @MainActor
    @ViewBuilder
    func tracingAgentColumn(_ branch: AgentColumnWitness.Branch, in state: WindowState) -> some View {
        if StartupPhaseLog.tracesWindowLifecycle {
            background {
                AgentColumnWitness(branch: branch, state: state)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            self
        }
    }
}

/// Native lifetime, not SwiftUI value creation or appearance. Layout counts
/// measure this witness only; they do not attribute a hosting transaction.
struct AgentColumnWitness: NSViewRepresentable {
    enum Branch: Int { case sidebar = 1, detail, unavailable = 4, sharedReader }

    let branch: Branch
    let state: WindowState

    func makeNSView(context: Context) -> Probe {
        Probe(branch: branch, state: state)
    }

    func updateNSView(_ nsView: Probe, context: Context) {}

    static func dismantleNSView(_ nsView: Probe, coordinator: ()) {
        nsView.finish()
    }

    @MainActor
    final class Probe: NSView {
        private static var sequence = 0
        private let windowID: Int
        private let column: WorkspaceRevealTrace.Column
        private let identity: [String: Int]
        private var layouts = 0
        private var finished = false

        init(branch: Branch, state: WindowState) {
            let start = DispatchTime.now()
            Self.sequence += 1
            windowID = state.windowID
            column = branch == .sidebar ? .sidebar : .detail
            identity = ["column": column.rawValue, "branch": branch.rawValue, "mount": Self.sequence]
            super.init(frame: .zero)
            var fields = WorkspaceRevealTrace.nativeFields(state)
            if branch == .detail {
                let snapshot = state.agentModeViewModel.ui.transcript.snapshot
                fields.merge(WorkspaceRevealTrace.Transcript(snapshot).fields) { _, new in new }
            }
            emit(.created, fields, at: start)
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                emit(.attached, ["native": window.windowNumber])
            } else {
                emit(.detached)
            }
        }

        override func layout() {
            super.layout()
            guard !finished else { return }
            let time = DispatchTime.now()
            layouts += 1
            WorkspaceRevealTrace.layout(window: windowID, column: column, at: time)
            if layouts == 1 { emit(.firstLayout, at: time) }
        }

        func finish() {
            emit(.dismantled, ["count": layouts])
            finished = true
        }

        private func emit(_ point: WorkspaceRevealTrace.Milestone, _ fields: [String: Int] = [:], at time: DispatchTime = .now()) {
            guard !finished else { return }
            WorkspaceRevealTrace.record(point, window: windowID, fields: identity.merging(fields) { old, _ in old }, at: time)
        }
    }
}

// Sidebar views extracted to Components/AgentSessionsSidebarView.swift
// Transcript scroll types extracted to Components/AgentTranscriptScrollTypes.swift

struct AgentModeChatDetailView: View {
    typealias BottomReveal = AgentTranscriptPaneView.BottomReveal
    static let scrollButtonVisibilityThreshold = AgentTranscriptPaneView.scrollButtonVisibilityThreshold

    private struct TranscriptHostInputs: Equatable {
        let agentModeVMID: ObjectIdentifier
        let transcriptUIID: ObjectIdentifier
        let runInteractionUIID: ObjectIdentifier
        let statusPillsUIID: ObjectIdentifier
        let contextBuilderAgentVMID: ObjectIdentifier
        let isContextBuilderQuestionPresented: Bool
        let oracleViewModelID: ObjectIdentifier
        let promptManagerID: ObjectIdentifier
        let stressHarnessID: ObjectIdentifier?
        let windowID: Int
        let currentTabID: UUID?
        let codexManagedLoginAction: CodexManagedLoginAction
        let composerBottomInset: CGFloat
        let transcriptBottomClearance: CGFloat
    }

    let agentModeVM: AgentModeViewModel
    let transcriptUI: AgentTranscriptUIStore
    let runInteractionUI: AgentRunInteractionUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let isContextBuilderQuestionPresented: Bool
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    #if DEBUG
        let stressHarness: AgentChatStressHarness?
    #endif
    let runtimeVM: AgentRuntimeSidebarViewModel
    let windowID: Int
    let currentTabID: UUID?
    let codexManagedLoginAction: CodexManagedLoginAction

    @State private var composerBottomInset: CGFloat = 0
    @State private var transcriptBottomClearance: CGFloat = 0
    @State private var resetTextFieldTrigger = false
    // Held without observation so drag updates re-render only the overlay, not the pane.
    @State private var attachmentDropController = AgentAttachmentDropController()
    @FocusState private var isInputFocused: Bool

    @State private var unavailableRemovalTarget: AgentUnavailableTabClose?
    @State private var showsUnavailableRemovalConfirmation = false
    @State private var unavailableRemovalNotice = ""
    @State private var showsUnavailableRemovalNotice = false

    private var baseInputBarHeight: CGFloat {
        ComposerChrome<EmptyView, EmptyView>.baseBarHeight + AgentInputBar.footerHeight
    }

    private var stressHarnessID: ObjectIdentifier? {
        #if DEBUG
            stressHarness.map(ObjectIdentifier.init)
        #else
            nil
        #endif
    }

    private var transcriptHostInputs: TranscriptHostInputs {
        TranscriptHostInputs(
            agentModeVMID: ObjectIdentifier(agentModeVM),
            transcriptUIID: ObjectIdentifier(transcriptUI),
            runInteractionUIID: ObjectIdentifier(runInteractionUI),
            statusPillsUIID: ObjectIdentifier(statusPillsUI),
            contextBuilderAgentVMID: ObjectIdentifier(contextBuilderAgentVM),
            isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
            oracleViewModelID: ObjectIdentifier(oracleViewModel),
            promptManagerID: ObjectIdentifier(promptManager),
            stressHarnessID: stressHarnessID,
            windowID: windowID,
            currentTabID: currentTabID,
            codexManagedLoginAction: codexManagedLoginAction,
            composerBottomInset: composerBottomInset,
            transcriptBottomClearance: transcriptBottomClearance
        )
    }

    #if DEBUG
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            workspaceSearchService: WorkspaceSearchService,
            selectionCoordinator: WorkspaceSelectionCoordinator,
            stressHarness: AgentChatStressHarness?,
            runtimeVM: AgentRuntimeSidebarViewModel,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction
        ) {
            self.agentModeVM = agentModeVM
            self.transcriptUI = transcriptUI
            self.runInteractionUI = runInteractionUI
            self.statusPillsUI = statusPillsUI
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.workspaceSearchService = workspaceSearchService
            self.selectionCoordinator = selectionCoordinator
            self.stressHarness = stressHarness
            self.runtimeVM = runtimeVM
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
        }
    #else
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            workspaceSearchService: WorkspaceSearchService,
            selectionCoordinator: WorkspaceSelectionCoordinator,
            runtimeVM: AgentRuntimeSidebarViewModel,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction
        ) {
            self.agentModeVM = agentModeVM
            self.transcriptUI = transcriptUI
            self.runInteractionUI = runInteractionUI
            self.statusPillsUI = statusPillsUI
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.workspaceSearchService = workspaceSearchService
            self.selectionCoordinator = selectionCoordinator
            self.runtimeVM = runtimeVM
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
        }
    #endif

    func requestUnavailableTabRemoval(tabID: UUID, retry: AgentTranscriptRetryTarget? = nil) {
        Task {
            let target = await agentModeVM.prepareUnavailableTabClose(tabID: tabID, retry: retry)
            guard agentModeVM.currentTabID == tabID else { return }
            guard let target else {
                unavailableRemovalNotice = "Couldn’t verify that this tab can close safely. Check for drafts or active work in Chat and Context Builder, then try again."
                showsUnavailableRemovalNotice = true
                return
            }
            unavailableRemovalTarget = target
            showsUnavailableRemovalConfirmation = true
        }
    }

    func requestUnavailableTabRemoval(_ session: AgentTabSession, retry: AgentTranscriptRetryTarget? = nil) {
        Task {
            let target = await agentModeVM.prepareUnavailableTabClose(for: session, retry: retry)
            guard agentModeVM.currentTabID == session.tabID, agentModeVM.sessions[session.tabID] === session else { return }
            guard let target else {
                unavailableRemovalNotice = "Couldn’t verify that this tab can close safely. Check for drafts or active work in Chat and Context Builder, then try again."
                showsUnavailableRemovalNotice = true
                return
            }
            unavailableRemovalTarget = target
            showsUnavailableRemovalConfirmation = true
        }
    }

    private func confirmUnavailableTabRemoval(_ close: AgentUnavailableTabClose) {
        unavailableRemovalTarget = nil
        Task {
            switch await agentModeVM.removeUnavailableTab(close.target, savedChatProof: close.chatProof) {
            case .removed:
                return
            case .refused:
                unavailableRemovalNotice = "The tab changed or has work that would be lost. Review it before removing it."
            case .workspaceSaveUnconfirmed:
                unavailableRemovalNotice = "The workspace save could not be confirmed. Check whether the tab is still present."
            }
            showsUnavailableRemovalNotice = true
        }
    }

    var body: some View {
        #if DEBUG
            let _ = agentModeVM.perfRecorder.increment("ui.body.agentChatDetail", tabID: currentTabID)
        #endif
        VStack(spacing: 0) {
            AgentSessionRestorationRecoverySlot(
                agentModeVM: agentModeVM,
                transcriptUI: transcriptUI,
                currentTabID: currentTabID,
                onRemove: { requestUnavailableTabRemoval(tabID: $0) }
            )
            // Main content area with floating input bar
            ZStack(alignment: .bottom) {
                // Background layer: fixed-size transcript host + fixed spacer for the base bar
                VStack(spacing: 0) {
                    AgentTranscriptFixedSizeHost(inputs: transcriptHostInputs) { environment in
                        transcriptPane
                            .applyingTranscriptHostEnvironment(environment)
                    }
                    Color.clear
                        .frame(height: baseInputBarHeight)
                }

                // Floating input bar isolated behind Equatable so transcript delta publishes
                // do not re-evaluate AgentComposerView/ComposerChrome on every stream flush.
                AgentIsolatedInputBar(
                    agentModeVM: agentModeVM,
                    composerUI: agentModeVM.ui.composer,
                    statusPillsUI: agentModeVM.ui.statusPills,
                    oracleViewModel: oracleViewModel,
                    promptManager: promptManager,
                    workspaceSearchService: workspaceSearchService,
                    selectionCoordinator: selectionCoordinator,
                    runtimeVM: runtimeVM,
                    windowID: windowID,
                    currentTabID: currentTabID,
                    resetTextFieldTrigger: $resetTextFieldTrigger,
                    resetTextFieldValue: resetTextFieldTrigger,
                    composerBottomInset: $composerBottomInset,
                    transcriptBottomClearance: $transcriptBottomClearance,
                    isFocused: _isInputFocused
                )
                .equatable()
            }
            .frame(maxHeight: .infinity)
            .overlay {
                AgentAttachmentDropOverlay(controller: attachmentDropController)
            }
            .onDrop(of: AgentAttachmentPaneDropDelegate.acceptedTypes, delegate: attachmentPaneDropDelegate)
            .environment(\.agentAttachmentDropController, attachmentDropController)
            .environment(\.agentAttachmentDropHandler, .init(
                tabID: currentTabID, perform: attachmentPaneDropDelegate.performDrop(pasteboard:)
            ))
        }
        .alert(
            unavailableRemovalTarget?.target.archiving == true ? "Archive this tab?" : "Remove this tab from the workspace?",
            isPresented: $showsUnavailableRemovalConfirmation,
            presenting: unavailableRemovalTarget
        ) { close in
            Button("Cancel", role: .cancel) { unavailableRemovalTarget = nil }
            Button(close.target.archiving ? "Archive Tab" : "Remove Tab") { confirmUnavailableTabRemoval(close) }
        } message: { close in
            if close.target.archiving {
                Text("This tab has saved chats. Archiving removes it from the active list and keeps those chats with the tab in Archived.")
            } else {
                Text("This won't delete any saved conversation files or revoke oversight links.")
            }
        }
        .alert("Close Unavailable Tab", isPresented: $showsUnavailableRemovalNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableRemovalNotice)
        }
    }

    private var transcriptPane: AgentTranscriptPaneView {
        #if DEBUG
            AgentTranscriptPaneView(
                agentModeVM: agentModeVM,
                transcriptUI: transcriptUI,
                runInteractionUI: runInteractionUI,
                statusPillsUI: statusPillsUI,
                contextBuilderAgentVM: contextBuilderAgentVM,
                isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                oracleViewModel: oracleViewModel,
                promptManager: promptManager,
                stressHarness: stressHarness,
                windowID: windowID,
                currentTabID: currentTabID,
                codexManagedLoginAction: codexManagedLoginAction,
                composerBottomInset: composerBottomInset,
                transcriptBottomClearance: transcriptBottomClearance,
                onFocusInput: { isInputFocused = true },
                onRequestUnavailableTabRemoval: { session, retry in
                    requestUnavailableTabRemoval(session, retry: retry)
                }
            )
        #else
            AgentTranscriptPaneView(
                agentModeVM: agentModeVM,
                transcriptUI: transcriptUI,
                runInteractionUI: runInteractionUI,
                statusPillsUI: statusPillsUI,
                contextBuilderAgentVM: contextBuilderAgentVM,
                isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                oracleViewModel: oracleViewModel,
                promptManager: promptManager,
                windowID: windowID,
                currentTabID: currentTabID,
                codexManagedLoginAction: codexManagedLoginAction,
                composerBottomInset: composerBottomInset,
                transcriptBottomClearance: transcriptBottomClearance,
                onFocusInput: { isInputFocused = true },
                onRequestUnavailableTabRemoval: { session, retry in
                    requestUnavailableTabRemoval(session, retry: retry)
                }
            )
        #endif
    }

    var attachmentPaneDropDelegate: AgentAttachmentPaneDropDelegate {
        let tabID = currentTabID
        let agentModeVM = agentModeVM
        return AgentAttachmentPaneDropDelegate(
            controller: attachmentDropController,
            currentTabID: { tabID },
            prepareAttach: { tabID in
                let attach = agentModeVM.prepareAttachmentIntake(tabID: tabID)
                let hold = agentModeVM.beginDraftAttachmentIntake(tabID: tabID)
                return { urls, failures in
                    defer { hold?.cancel() }
                    await attach(urls, failures)
                }
            }
        )
    }
}

/// Keeps the recovery banner slot out of `transcriptUI` streaming invalidations and decoupled from live sessions.
private struct AgentSessionRestorationRecoverySlot: View {
    let agentModeVM: AgentModeViewModel
    let transcriptUI: AgentTranscriptUIStore
    let currentTabID: UUID?
    let onRemove: @MainActor (UUID) -> Void
    @State private var visibleNotice: AgentSessionRestorationRecoveryNotice?

    private static func visibleNotice(
        for snapshot: AgentTranscriptUISnapshot,
        tabID: UUID?
    ) -> AgentSessionRestorationRecoveryNotice? {
        guard let tabID, snapshot.currentTabID == tabID else { return nil }
        if case .unavailable(_, .some) = snapshot.panePresentation {
            return nil
        }
        return snapshot.restorationRecoveryNotice
    }

    var body: some View {
        Group {
            if let currentTabID, let visibleNotice {
                AgentSessionRestorationRecoveryView(
                    tabID: currentTabID,
                    notice: visibleNotice,
                    viewModel: agentModeVM,
                    onRemove: { onRemove(currentTabID) }
                )
            }
        }
        .onChange(of: currentTabID, initial: true) { _, tabID in
            visibleNotice = Self.visibleNotice(for: transcriptUI.snapshot, tabID: tabID)
        }
        .onReceive(
            transcriptUI.$snapshot
                .map { Self.visibleNotice(for: $0, tabID: currentTabID) }
                .removeDuplicates()
        ) { next in
            if next != visibleNotice {
                visibleNotice = next
            }
        }
    }
}

/// Hosted inside `AgentTranscriptFixedSizeHost` so streaming transcript and run-interaction
/// updates stay inside the child `NSHostingView` and never invalidate the enclosing window.
struct AgentTranscriptPaneView: View {
    let agentModeVM: AgentModeViewModel
    @ObservedObject var transcriptUI: AgentTranscriptUIStore
    @ObservedObject var runInteractionUI: AgentRunInteractionUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let isContextBuilderQuestionPresented: Bool
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    #if DEBUG
        let stressHarness: AgentChatStressHarness?
    #endif
    let windowID: Int
    let currentTabID: UUID?
    let codexManagedLoginAction: CodexManagedLoginAction
    let composerBottomInset: CGFloat
    let transcriptBottomClearance: CGFloat
    let onFocusInput: @MainActor () -> Void
    let onRequestUnavailableTabRemoval: @MainActor (AgentTabSession, AgentTranscriptRetryTarget?) -> Void
    @ObservedObject var workflowToolSettings = ToolAvailabilityStore.shared
    @ObservedObject var workflowStore: AgentWorkflowStore = .shared
    @ObservedObject var fontScale = FontScaleManager.shared
    var fontPreset: FontScalePreset {
        fontScale.preset
    }

    // MARK: - Consolidated Scroll State

    @State var scrollViewState = AgentTranscriptScrollViewState()
    @State var lastPresentedPendingSendByTab: [UUID: UUID] = [:]
    @StateObject var scrollEngine = AgentTranscriptScrollEngine()
    @State var isTranscriptWindowExpanded = false

    // MARK: - Computed Shims (bridge existing references to struct members)

    // These shims bridge existing references to struct members without renaming
    // every call site. They are removed as code migrates to coordinators.

    var presentation: TranscriptPresentationViewState {
        get { scrollViewState.presentation }
        nonmutating set { scrollViewState.presentation = newValue }
    }

    var attachment: FollowAttachmentState {
        get { scrollEngine.attachment }
        nonmutating set {
            scrollEngine.attachment = newValue
            syncScrollOverlayButtons()
        }
    }

    var bottomAffordance: AgentTranscriptBottomAffordanceState {
        get { scrollEngine.bottomAffordance }
        nonmutating set {
            scrollEngine.bottomAffordance = newValue
            syncScrollOverlayButtons()
        }
    }

    func syncScrollOverlayButtons() {
        #if DEBUG
            let showForceDetach = shouldShowStressForceDetachButton
        #else
            let showForceDetach = false
        #endif
        scrollEngine.scrollOverlayButtonStore.update(
            showScrollToBottom: shouldShowScrollToBottomButton,
            showStressForceDetach: showForceDetach
        )
    }

    var pinnedMaintenance: PinnedMaintenanceState {
        get { scrollEngine.pinnedMaintenance }
        nonmutating set { scrollEngine.pinnedMaintenance = newValue }
    }

    var smoothSend: SmoothSendEnvelopeState {
        get { scrollEngine.smoothSend }
        nonmutating set { scrollEngine.smoothSend = newValue }
    }

    var rehydrate: RehydrateRestoreState {
        get { scrollEngine.rehydrate }
        nonmutating set { scrollEngine.rehydrate = newValue }
    }

    var detachedRebase: DetachedRebaseCaptureState {
        get { scrollEngine.detachedRebase }
        nonmutating set { scrollEngine.detachedRebase = newValue }
    }

    var userScroll: UserScrollInteractionState {
        get { scrollEngine.userScroll }
        nonmutating set { scrollEngine.userScroll = newValue }
    }

    var bottomScrollOutcome: BottomScrollOutcomeState {
        get { scrollEngine.bottomScrollOutcome }
        nonmutating set { scrollEngine.bottomScrollOutcome = newValue }
    }

    @State var pendingBottomReveal: PendingBottomReveal?

    var programmaticScrollGate: ProgrammaticScrollGate {
        get { scrollEngine.programmaticScrollGate }
        nonmutating set { scrollEngine.programmaticScrollGate = newValue }
    }

    // 2a: TranscriptPresentationViewState shims
    var scrollMetrics: AgentTranscriptScrollMetrics {
        scrollEngine.scrollMetrics
    }

    var legacyIsNearBottom: Bool {
        get { presentation.legacyIsNearBottom }
        nonmutating set {
            guard newValue != legacyIsNearBottom else { return }
            presentation.legacyIsNearBottom = newValue
            syncScrollOverlayButtons()
        }
    }

    var didChatChange: Bool {
        get { scrollEngine.rehydrate.didChatChange }
        nonmutating set { scrollEngine.rehydrate.didChatChange = newValue }
    }

    var transcriptScrollResetRevision: Int {
        get { presentation.transcriptScrollResetRevision }
        nonmutating set { presentation.transcriptScrollResetRevision = newValue }
    }

    var activationRepaintRemountKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.activationRepaintRemountKey }
        nonmutating set { scrollEngine.rehydrate.activationRepaintRemountKey = newValue }
    }

    var activationRepaintRemountCount: Int {
        get { scrollEngine.rehydrate.activationRepaintRemountCount }
        nonmutating set { scrollEngine.rehydrate.activationRepaintRemountCount = newValue }
    }

    var showCompressedHistory: Bool {
        get { presentation.showCompressedHistory }
        nonmutating set { presentation.showCompressedHistory = newValue }
    }

    var pendingCompressionRestoreStrategy: AgentTranscriptCompressionRestoreStrategy? {
        get { scrollEngine.pendingCompressionRestoreStrategy }
        nonmutating set { scrollEngine.pendingCompressionRestoreStrategy = newValue }
    }

    var transcriptBlockExpansion: [String: Bool] {
        get { presentation.transcriptBlockExpansion }
        nonmutating set { presentation.transcriptBlockExpansion = newValue }
    }

    var transcriptBlockDefaultExpansion: [String: Bool] {
        get { presentation.transcriptBlockDefaultExpansion }
        nonmutating set { presentation.transcriptBlockDefaultExpansion = newValue }
    }

    var hasUserInteractedWithScroll: Bool {
        get { scrollEngine.hasUserInteractedWithScroll }
        nonmutating set { scrollEngine.hasUserInteractedWithScroll = newValue }
    }

    var isUserInteractingWithScroll: Bool {
        get { scrollEngine.isUserInteractingWithScroll }
        nonmutating set { scrollEngine.isUserInteractingWithScroll = newValue }
    }

    // 2b: FollowAttachmentState shims
    var isPinnedToLiveBottom: Bool {
        get { attachment.isPinnedToLiveBottom }
        nonmutating set { attachment.isPinnedToLiveBottom = newValue }
    }

    var userDetachedAutoFollow: Bool {
        get { attachment.userDetachedAutoFollow }
        nonmutating set { attachment.userDetachedAutoFollow = newValue }
    }

    var shouldRestorePinnedBottomAfterBlocker: Bool {
        get { attachment.shouldRestorePinnedBottomAfterBlocker }
        nonmutating set { attachment.shouldRestorePinnedBottomAfterBlocker = newValue }
    }

    var manualDetachOverrideUntil: Date? {
        get { attachment.manualDetachOverrideUntil }
        nonmutating set { attachment.manualDetachOverrideUntil = newValue }
    }

    var repinGraceState: RepinGraceState? {
        get { attachment.repinGraceState }
        nonmutating set { attachment.repinGraceState = newValue }
    }

    // 2c: PinnedMaintenanceState shims
    var pinnedBottomMaintenanceGate: WorkItemGate {
        get { pinnedMaintenance.gate }
        nonmutating set { pinnedMaintenance.gate = newValue }
    }

    var pinnedMaintenanceGeneration: UInt64 {
        pinnedMaintenance.generation
    }

    var pendingPinnedMaintenanceRequest: AgentTranscriptPinnedMaintenanceRequest? {
        get { pinnedMaintenance.pendingRequest }
        nonmutating set { pinnedMaintenance.pendingRequest = newValue }
    }

    var deferredPinnedMaintenanceRequestAfterSmoothSend: AgentTranscriptPinnedMaintenanceRequest? {
        get { pinnedMaintenance.deferredRequestAfterSmoothSend }
        nonmutating set { pinnedMaintenance.deferredRequestAfterSmoothSend = newValue }
    }

    var pendingPinnedBottomSource: PinnedBottomRequestSource? {
        get { pendingPinnedMaintenanceRequest?.source }
        nonmutating set {
            guard let newValue else {
                pendingPinnedMaintenanceRequest = nil
                return
            }
            pendingPinnedMaintenanceRequest = pinnedMaintenance.makeRequest(source: newValue)
        }
    }

    var deferredPinnedCorrectionAfterSmoothSend: PinnedBottomRequestSource? {
        get { deferredPinnedMaintenanceRequestAfterSmoothSend?.source }
        nonmutating set {
            guard let newValue else {
                deferredPinnedMaintenanceRequestAfterSmoothSend = nil
                return
            }
            deferredPinnedMaintenanceRequestAfterSmoothSend = pinnedMaintenance.makeRequest(source: newValue)
        }
    }

    var pinnedTranscriptChangeSuppressionUntil: Date? {
        get { pinnedMaintenance.transcriptChangeSuppressionUntil }
        nonmutating set { pinnedMaintenance.transcriptChangeSuppressionUntil = newValue }
    }

    var pinnedIdleTransitionManualDetachUntil: Date? {
        get { pinnedMaintenance.idleTransitionManualDetachUntil }
        nonmutating set { pinnedMaintenance.idleTransitionManualDetachUntil = newValue }
    }

    var lastPinnedBottomRequestAt: Date? {
        get { pinnedMaintenance.lastRequestAt }
        nonmutating set { pinnedMaintenance.lastRequestAt = newValue }
    }

    var lastBottomSettleAt: Date? {
        get { pinnedMaintenance.lastSettleAt }
        nonmutating set { pinnedMaintenance.lastSettleAt = newValue }
    }

    var bottomClearanceSuppressionUntil: Date? {
        get { pinnedMaintenance.bottomClearanceSuppressionUntil }
        nonmutating set { pinnedMaintenance.bottomClearanceSuppressionUntil = newValue }
    }

    var pinnedBottomProtectionUntil: Date? {
        get { pinnedMaintenance.protectionUntil }
        nonmutating set { pinnedMaintenance.protectionUntil = newValue }
    }

    var lastTranscriptChangePinnedMaintenanceRevision: Int? {
        get { pinnedMaintenance.lastTranscriptChangeRevision }
        nonmutating set { pinnedMaintenance.lastTranscriptChangeRevision = newValue }
    }

    // 2d: SmoothSendEnvelopeState shims
    var smoothPinnedSendState: SmoothPinnedSendState? {
        get { smoothSend.state }
        nonmutating set { smoothSend.state = newValue }
    }

    var smoothPinnedSendLaunchGate: WorkItemGate {
        get { smoothSend.launchGate }
        nonmutating set { smoothSend.launchGate = newValue }
    }

    var lastSeenUserMessageID: UUID? {
        get { smoothSend.lastSeenUserMessageID }
        nonmutating set { smoothSend.lastSeenUserMessageID = newValue }
    }

    // 2e: RehydrateRestoreState shims
    var rehydrateRestorePhase: AgentTranscriptRehydrateRestorePhase {
        get { scrollEngine.rehydrate.phase }
        nonmutating set { scrollEngine.rehydrate.phase = newValue }
    }

    var rehydrateLayoutPassToken: UInt64 {
        get { scrollEngine.rehydrate.layoutPassToken }
        nonmutating set { scrollEngine.rehydrate.layoutPassToken = newValue }
    }

    var lastSettledRehydrateRetryKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.lastSettledRetryKey }
        nonmutating set { scrollEngine.rehydrate.lastSettledRetryKey = newValue }
    }

    var currentRehydrateLayoutSampleKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.currentLayoutSampleKey }
        nonmutating set { scrollEngine.rehydrate.currentLayoutSampleKey = newValue }
    }

    // 2g: DetachedRebaseCaptureState shims
    var detachedPresentationRevisionCheckToken: UInt64 {
        get { detachedRebase.presentationRevisionCheckToken }
        nonmutating set { detachedRebase.presentationRevisionCheckToken = newValue }
    }

    // 2h: UserScrollInteractionState shims
    var currentUserScrollPhase: AgentTranscriptUserScrollPhase {
        get { userScroll.phase }
        nonmutating set { userScroll.phase = newValue }
    }

    var activeUserScrollSession: AgentTranscriptUserScrollSession? {
        get { userScroll.session }
        nonmutating set { userScroll.session = newValue }
    }

    var lastCompletedUserScrollSession: AgentTranscriptCompletedUserScrollSession? {
        get { userScroll.lastCompletedSession }
        nonmutating set { userScroll.lastCompletedSession = newValue }
    }

    var lastUserScrollIntent: DetachedManualScrollDirection {
        get { userScroll.lastIntent }
        nonmutating set { userScroll.lastIntent = newValue }
    }

    var lastUserScrollIntentAt: Date? {
        get { userScroll.lastIntentAt }
        nonmutating set { userScroll.lastIntentAt = newValue }
    }

    // 2i: BottomScrollOutcomeState shims
    var pendingBottomScrollOutcome: PendingBottomScrollOutcome? {
        get { bottomScrollOutcome.pendingOutcome }
        nonmutating set { bottomScrollOutcome.pendingOutcome = newValue }
    }

    var pendingBottomScrollOutcomeLastLayoutMutationAt: Date? {
        get { bottomScrollOutcome.lastLayoutMutationAt }
        nonmutating set { bottomScrollOutcome.lastLayoutMutationAt = newValue }
    }

    var pendingBottomScrollOutcomeGenerationToken: UInt64 {
        get { bottomScrollOutcome.generationToken }
        nonmutating set { bottomScrollOutcome.generationToken = newValue }
    }

    var deferredPendingBottomScrollOutcomeTask: Task<Void, Never>? {
        get { bottomScrollOutcome.deferredResolveTask }
        nonmutating set { bottomScrollOutcome.deferredResolveTask = newValue }
    }

    #if DEBUG
        var stressTelemetryState: AgentChatStressTelemetryState {
            get { scrollEngine.stressTelemetryState }
            nonmutating set { scrollEngine.stressTelemetryState = newValue }
        }

        var lastTelemetryDistanceToBottom: CGFloat? {
            get { scrollEngine.lastTelemetryDistanceToBottom }
            nonmutating set { scrollEngine.lastTelemetryDistanceToBottom = newValue }
        }

        @State var visibleToolCardRenderStatesByID: [UUID: AgentToolCardRenderState] = [:]
    #endif

    /// Reserved layout height for the running status row.
    /// Keeping this slot stable prevents scroll-jumps when status appears/disappears.
    var runningIndicatorReservedHeight: CGFloat {
        fontPreset.scaledMetric(24)
    }

    static let scrollButtonVisibilityThreshold: CGFloat = 24
    static let detachDistanceThreshold: CGFloat = scrollButtonVisibilityThreshold
    static let repinDistanceThreshold: CGFloat = 18
    static let repinGraceDuration: TimeInterval = 0.9
    static let smoothPinnedSendMaxDuration: TimeInterval = 8.0
    static let stagedSmoothSendStabilizationDelay: TimeInterval = 0.12
    static let pinnedBottomProtectionDuration: TimeInterval = 0.35
    static let pinnedBottomProtectionNearBottomThreshold: CGFloat = 24
    static let bottomBoundDetachedRearmInteractionMaxAge: TimeInterval = 0.8
    static let bottomBoundDetachedRearmMeaningfulProgressThreshold: CGFloat = 12
    static let bottomBoundDetachedRearmInvalidationThreshold: CGFloat = 8
    static let actualBottomRepinDistanceThreshold: CGFloat = 1
    static let stagedSmoothSendMinimumAnimationDistance: CGFloat = 64
    static let pinnedTranscriptChangeUpwardIntentLeadWindow: TimeInterval = 0.35
    static let pinnedIdleTransitionManualDetachLeadWindow: TimeInterval = 1.2
    static let pinnedIdleTransitionManualDetachDistanceThreshold: CGFloat = 6
    static let manualDetachOverrideDuration: TimeInterval = 0.75
    static let userScrollIntentFreshnessDuration: TimeInterval = 0.4
    static let manualScrollEffectDistanceThreshold: CGFloat = 24
    static let manualScrollVisibleMinYEffectThreshold: CGFloat = 12
    static let manualScrollProgressDistanceThreshold: CGFloat = 8
    static let manualScrollProgressVisibleMinYThreshold: CGFloat = 6
    static let scrollToBottomSuccessDistanceThreshold: CGFloat = scrollButtonVisibilityThreshold
    static let bottomScrollOutcomeLayoutQuietPeriod: TimeInterval = 0.12
    static let bottomScrollOutcomeMaxPendingAge: TimeInterval = 0.75
    static let bottomScrollOutcomeContentHeightMutationThreshold: CGFloat = 2
    static let bottomScrollOutcomeViewportHeightMutationThreshold: CGFloat = 2
    static let restoreScrollResponsivenessSuppressionDuration: TimeInterval = 0.35
    static let rawScrollHistoryAvailabilityEpsilon: CGFloat = 1

    #if DEBUG
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            stressHarness: AgentChatStressHarness?,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction,
            composerBottomInset: CGFloat,
            transcriptBottomClearance: CGFloat,
            onFocusInput: @escaping @MainActor () -> Void,
            onRequestUnavailableTabRemoval: @escaping @MainActor (AgentTabSession, AgentTranscriptRetryTarget?) -> Void
        ) {
            self.agentModeVM = agentModeVM
            _transcriptUI = ObservedObject(wrappedValue: transcriptUI)
            _runInteractionUI = ObservedObject(wrappedValue: runInteractionUI)
            self.statusPillsUI = statusPillsUI
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.stressHarness = stressHarness
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
            self.composerBottomInset = composerBottomInset
            self.transcriptBottomClearance = transcriptBottomClearance
            self.onFocusInput = onFocusInput
            self.onRequestUnavailableTabRemoval = onRequestUnavailableTabRemoval
        }
    #else
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction,
            composerBottomInset: CGFloat,
            transcriptBottomClearance: CGFloat,
            onFocusInput: @escaping @MainActor () -> Void,
            onRequestUnavailableTabRemoval: @escaping @MainActor (AgentTabSession, AgentTranscriptRetryTarget?) -> Void
        ) {
            self.agentModeVM = agentModeVM
            _transcriptUI = ObservedObject(wrappedValue: transcriptUI)
            _runInteractionUI = ObservedObject(wrappedValue: runInteractionUI)
            self.statusPillsUI = statusPillsUI
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
            self.composerBottomInset = composerBottomInset
            self.transcriptBottomClearance = transcriptBottomClearance
            self.onFocusInput = onFocusInput
            self.onRequestUnavailableTabRemoval = onRequestUnavailableTabRemoval
        }
    #endif

    var body: some View {
        #if DEBUG
            let _ = agentModeVM.perfRecorder.increment("ui.body.agentTranscriptPane", tabID: currentTabID)
        #endif
        chatTranscript
    }
}

/// A failed restore must remain visible and recoverable without overwriting its original identity.
struct AgentSessionRestorationRecoveryView: View {
    let tabID: UUID
    private let staticNotice: AgentSessionRestorationRecoveryNotice?
    private let observesTranscriptStore: Bool
    let viewModel: AgentModeViewModel
    let onRemove: () -> Void
    @State private var observedNotice: AgentSessionRestorationRecoveryNotice?

    init(
        tabID: UUID,
        notice: AgentSessionRestorationRecoveryNotice?,
        viewModel: AgentModeViewModel,
        onRemove: @escaping () -> Void
    ) {
        self.tabID = tabID
        staticNotice = notice
        observesTranscriptStore = false
        self.viewModel = viewModel
        self.onRemove = onRemove
        _observedNotice = State(initialValue: notice)
    }

    /// Transitional compatibility initializer for callers still passing a session handle; observes
    /// `AgentTranscriptUIStore` values rather than `AgentTabSession.objectWillChange`.
    init(
        session: AgentTabSession,
        viewModel: AgentModeViewModel,
        onRemove: @escaping () -> Void
    ) {
        tabID = session.tabID
        staticNotice = nil
        observesTranscriptStore = true
        self.viewModel = viewModel
        self.onRemove = onRemove
        _observedNotice = State(initialValue: viewModel.ui.transcript.restorationRecoveryNotice(for: tabID))
    }

    private var displayedNotice: AgentSessionRestorationRecoveryNotice? {
        observesTranscriptStore ? observedNotice : staticNotice
    }

    var body: some View {
        VStack(spacing: 0) {
            switch displayedNotice {
            case let .restoration(message, offersClose)?:
                restorationRow(message, offersClose: offersClose)
            case .initialSaveFailed?:
                recoveryRow("Couldn’t save this chat.", actionTitle: "Retry Saving") {
                    Task { _ = await viewModel.retrySessionInitialSave(tabID: tabID) }
                }
            case let .configurationFailed(message)?:
                recoveryRow(message, actionTitle: "New Session") {
                    Task { await viewModel.openNewAgentComposer() }
                }
            case nil:
                EmptyView()
            }
        }
        .onReceive(
            viewModel.ui.transcript.recoveryNoticeChanges
                .filter { [observesTranscriptStore, tabID] event in
                    observesTranscriptStore && event.tabID == tabID
                }
                .map(\.notice)
                .removeDuplicates()
        ) { next in
            if next != observedNotice {
                observedNotice = next
            }
        }
    }

    private func restorationRow(_ message: String, offersClose: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Menu("Recovery") {
                Button("Retry Loading") {
                    Task { _ = await viewModel.retrySessionRestoration(tabID: tabID) }
                }
                if offersClose {
                    Button("Close Tab…", action: onRemove)
                }
                Button("New Session") {
                    Task { await viewModel.openNewAgentComposer() }
                }
            }
            .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.1), ignoresSafeAreaEdges: [])
    }

    private func recoveryRow(_ message: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(message).font(.callout)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), ignoresSafeAreaEdges: [])
    }
}

/// Equatable firewall around `AgentInputBar` so streaming `transcriptUI` publishes in
/// `AgentModeChatDetailView` do not re-evaluate `AgentComposerView` / `ComposerChrome`.
@MainActor
private struct AgentIsolatedInputBar: View, @MainActor Equatable {
    let agentModeVM: AgentModeViewModel
    let composerUI: AgentComposerUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    let runtimeVM: AgentRuntimeSidebarViewModel
    let windowID: Int
    let currentTabID: UUID?
    let resetTextFieldTrigger: Binding<Bool>
    let resetTextFieldValue: Bool
    let composerBottomInset: Binding<CGFloat>
    let transcriptBottomClearance: Binding<CGFloat>
    let isFocused: FocusState<Bool>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentModeVM === rhs.agentModeVM
            && lhs.composerUI === rhs.composerUI
            && lhs.statusPillsUI === rhs.statusPillsUI
            && lhs.oracleViewModel === rhs.oracleViewModel
            && lhs.promptManager === rhs.promptManager
            && lhs.workspaceSearchService === rhs.workspaceSearchService
            && lhs.selectionCoordinator === rhs.selectionCoordinator
            && lhs.runtimeVM === rhs.runtimeVM
            && lhs.windowID == rhs.windowID
            && lhs.currentTabID == rhs.currentTabID
            && lhs.resetTextFieldValue == rhs.resetTextFieldValue
    }

    var body: some View {
        AgentInputBar(
            agentModeVM: agentModeVM,
            composerUI: composerUI,
            statusPillsUI: statusPillsUI,
            oracleViewModel: oracleViewModel,
            promptManager: promptManager,
            workspaceSearchService: workspaceSearchService,
            selectionCoordinator: selectionCoordinator,
            runtimeVM: runtimeVM,
            windowID: windowID,
            currentTabID: currentTabID,
            resetTextFieldTrigger: resetTextFieldTrigger,
            composerBottomInset: composerBottomInset,
            transcriptBottomClearance: transcriptBottomClearance,
            isFocused: isFocused
        )
    }
}
