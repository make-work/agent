import AppKit
import Combine
import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import SwiftUI
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

/// Handoff must not expose a child tab before the child is durable and its direct oversight grants
/// have been inherited. A failed first save remains recoverable, but cannot authorize inheritance.
@MainActor
final class AgentSessionLinkHandoffInheritanceTests: XCTestCase {
    #if DEBUG
        override func setUpWithError() throws {
            try super.setUpWithError()
            _ = try WorkspaceTestProcessSandbox.validate()
        }
    #endif

    @AgentSessionActor
    private func onSessionActor<T>(
        _ body: @AgentSessionActor () async throws -> T
    ) async rethrows -> T {
        try await body()
    }

    func testHandoffDurablySavesBeforeInheritanceAndActivation() async throws {
        try await withFixture { fixture in
            let (cutoffItemID, sourceSessionID, sourceAgent, sourceModelRaw, sourceReasoningEffortRaw, parentEndpoint) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(fixture.sourceSession.items.last?.id),
                    fixture.sourceSession.activeAgentSessionID,
                    fixture.sourceSession.selectedAgent,
                    fixture.sourceSession.selectedModelRaw,
                    fixture.sourceSession.selectedReasoningEffortRaw,
                    XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.sourceTabID))
                )
            }
            var events: [String] = []

            fixture.viewModel.test_setAgentSessionSaver { session, _, _ in
                // The source may also persist an adopted default; only the child's save fences inheritance.
                guard session.id != sourceSessionID else {
                    return fixture.rootURL.appendingPathComponent("source-session.json")
                }
                XCTAssertEqual(
                    fixture.window.promptManager.activeComposeTabID,
                    fixture.sourceTabID,
                    "the child must remain inactive until its first durable save completes"
                )
                events.append("save")
                return fixture.rootURL.appendingPathComponent("handoff-session.json")
            }
            fixture.viewModel.test_setAgentSessionLinkInheritanceHandler { parent, child in
                XCTAssertEqual(parent, parentEndpoint)
                XCTAssertNotEqual(child, parent)
                XCTAssertEqual(
                    fixture.window.promptManager.activeComposeTabID,
                    fixture.sourceTabID,
                    "inheritance must settle before child activation"
                )
                events.append("inherit")
                return .empty
            }

            let destinationTabID = try await fixture.viewModel.prepareHandoffToNewTab(
                upToItemID: cutoffItemID,
                destinationAgent: sourceAgent,
                destinationModelRaw: sourceModelRaw,
                destinationReasoningEffortRaw: sourceReasoningEffortRaw
            )

            try await AgentSessionActor.run {
                let destinationSession = try XCTUnwrap(fixture.viewModel.test_session(for: destinationTabID))
                let bindingToken = try XCTUnwrap(destinationSession.currentRestorationBindingToken)
                XCTAssertEqual(
                    destinationSession.restorationReadiness,
                    .authoritative(bindingToken, .freshBindingDurablyCreated)
                )
            }
            XCTAssertEqual(events, ["save", "inherit"])
            XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, destinationTabID)
        }
    }

    func testHandoffSaveFailureRetainsBlockedDestinationUntilExplicitRetry() async throws {
        enum ExpectedSaveFailure: Error { case failed }

        try await withFixture { fixture in
            let (cutoffItemID, sourceSessionID, sourceAgent, sourceModelRaw, sourceReasoningEffortRaw) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(fixture.sourceSession.items.last?.id),
                    fixture.sourceSession.activeAgentSessionID,
                    fixture.sourceSession.selectedAgent,
                    fixture.sourceSession.selectedModelRaw,
                    fixture.sourceSession.selectedReasoningEffortRaw
                )
            }
            var inheritanceWasCalled = false
            var failedSaveSessionIDs: [UUID] = []

            fixture.viewModel.test_setAgentSessionSaver { session, _, _ in
                failedSaveSessionIDs.append(session.id)
                throw ExpectedSaveFailure.failed
            }
            fixture.viewModel.test_setAgentSessionLinkInheritanceHandler { _, _ in
                inheritanceWasCalled = true
                return .empty
            }

            var partialFailure: SessionAdminPartialForkError?
            do {
                _ = try await fixture.viewModel.prepareHandoffToNewTab(
                    upToItemID: cutoffItemID,
                    destinationAgent: sourceAgent,
                    destinationModelRaw: sourceModelRaw,
                    destinationReasoningEffortRaw: sourceReasoningEffortRaw
                )
                XCTFail("An unacknowledged first save must not report a completed Handoff.")
            } catch let failure as SessionAdminPartialForkError {
                partialFailure = failure
            }
            let failure = try XCTUnwrap(partialFailure)
            XCTAssertEqual(failure.code, "persist_failed")
            let destination = try await AgentSessionActor.run {
                try XCTUnwrap(fixture.viewModel.test_sessions.values.first {
                    $0.activeAgentSessionID == failure.sessionID
                })
            }
            XCTAssertNotEqual(destination.tabID, fixture.sourceTabID)
            XCTAssertEqual(failedSaveSessionIDs.filter { $0 == failure.sessionID }, [failure.sessionID])
            let manager = fixture.window.workspaceManager
            let unbound = try XCTUnwrap(manager.uniqueSessionCarrier(tabID: destination.tabID))
            XCTAssertNil(unbound.tab.activeAgentSessionID, "The failed transcript must not publish its UUID to the workspace.")
            await AgentSessionActor.run {
                XCTAssertEqual(destination.activeAgentSessionID, failure.sessionID, "The same live writer must own the retry.")
                XCTAssertTrue(destination.qualifiedRestorationReadiness.isCreating)
                XCTAssertFalse(destination.permitsBoundOperationAndSave)
                XCTAssertNotNil(destination.operationAdmissionFailureMessage)
                XCTAssertNil(destination.saveDebounceTask, "Generic autosave cannot complete a failed configured creation.")
            }
            XCTAssertFalse(inheritanceWasCalled)
            XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, fixture.sourceTabID)
            let capturedRetry = await fixture.viewModel.captureSessionCreationRetry(for: destination)
            let retry = try XCTUnwrap(capturedRetry)
            await AgentSessionActor.run {
                XCTAssertTrue(retry.session === destination)
                XCTAssertEqual(retry.bindingToken.bindingIdentity.sessionID, failure.sessionID)
                XCTAssertEqual(retry.bindingToken, destination.currentRestorationBindingToken)
                XCTAssertNotNil(retry.expectedConfigurationStamp)
            }

            let workspaceID = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspaceID)
            let genericSave = await onSessionActor {
                await fixture.viewModel.test_persistence.flushSaveRequired(for: destination.tabID, workspaceID: workspaceID)
            }
            guard case .failure = genericSave else {
                return XCTFail("Only the captured creation owner may retry its configured first save.")
            }
            XCTAssertEqual(failedSaveSessionIDs.filter { $0 == failure.sessionID }, [failure.sessionID])
            let retryFile = fixture.rootURL.appendingPathComponent("handoff-retry.json")
            fixture.viewModel.test_setAgentSessionSaver { session, _, _ in
                guard session.id != sourceSessionID else {
                    return fixture.rootURL.appendingPathComponent("source-session.json")
                }
                XCTAssertEqual(session.id, failure.sessionID)
                try JSONEncoder().encode(session).write(to: retryFile, options: .atomic)
                return retryFile
            }
            let retried = await fixture.viewModel.retrySessionInitialSave(retry)
            XCTAssertTrue(retried)
            let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: retryFile))
            XCTAssertEqual(saved.id, failure.sessionID)
            XCTAssertEqual(saved.composeTabID, destination.tabID)
            let published = try XCTUnwrap(manager.uniqueSessionCarrier(tabID: destination.tabID))
            XCTAssertEqual(published.workspaceID, unbound.workspaceID)
            XCTAssertEqual(published.tab.activeAgentSessionID, saved.id)
            await AgentSessionActor.run {
                XCTAssertEqual(saved.toLiveItems().map(\.text), destination.items.map(\.text))
                XCTAssertEqual(destination.qualifiedRestorationReadiness, .authoritative(retry.bindingToken, .freshBindingDurablyCreated))
            }
            let retryAfterSave = await fixture.viewModel.captureSessionCreationRetry(for: destination)
            XCTAssertNil(retryAfterSave)
            XCTAssertFalse(inheritanceWasCalled, "Retrying persistence cannot manufacture oversight grants.")
            XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, fixture.sourceTabID)
        }
    }

    #if DEBUG
        func testColdClaudePickerSwitchesWithoutSheetUntilExplicitReview() async throws {
            _ = NSApplication.shared
            XCTAssertFalse(AppLaunchConfiguration.current.forcesMCPAutoStart)
            let previousPerfOverride = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            defer { AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previousPerfOverride) }
            for additionalWindow in [false, true] {
                var providerConstructions = 0
                var fixtures: [Fixture] = []
                do {
                    if additionalWindow {
                        try await fixtures.append(makeFixture(pickerProviderConstruction: { providerConstructions += 1 }))
                    }
                    let fixture = try await makeFixture(pickerProviderConstruction: { providerConstructions += 1 })
                    fixtures.append(fixture)
                    if additionalWindow {
                        // Opening the second workspace triggers a disk reload in the first.
                        // Both windows must still have a coherent workspace and session owner.
                        let first = fixtures[0]
                        let manager = first.window.workspaceManager
                        await manager.awaitWorkspaceReloadForTesting()
                        XCTAssertEqual(manager.activeWorkspace?.id, first.workspace.id)
                        XCTAssertEqual(manager.activeAgentSessionID(forTabID: first.sourceTabID), first.workspace.composeTabs.first?.activeAgentSessionID)
                    }
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (sourceModel, binding) = await AgentSessionActor.run {
                        session.selectedAgent = .claudeCode
                        session.selectedModelRaw = AgentModel.claudeOpus55.rawValue
                        session.setItemsSilently([.user("Hi", sequenceIndex: 0), .assistant("Hello", sequenceIndex: 1)], reason: .testOverride)
                        session.transcript = .empty
                        session.nextSequenceIndex = 2
                        session.runState = .completed
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                        return (session.selectedModelRaw, session.currentRestorationBindingToken)
                    }
                    vm.updateBindingsFromSession(session)
                    let workspaceID = fixture.window.workspaceManager.activeWorkspaceID
                    XCTAssertNotNil(binding)
                    XCTAssertNotNil(workspaceID)
                    XCTAssertTrue(vm.workspaceManager === fixture.window.workspaceManager)
                    XCTAssertTrue(vm.sessions[session.tabID] === session)
                    XCTAssertEqual(vm.currentTabID, session.tabID)
                    XCTAssertFalse(vm.ui.composer.props.areModelControlsDisabled)
                    let makeInput: (Binding<Bool>) -> AgentInputBar = { resetTrigger in AgentInputBar(
                        agentModeVM: vm, composerUI: vm.ui.composer, statusPillsUI: vm.ui.statusPills,
                        oracleViewModel: fixture.window.oracleViewModel,
                        promptManager: fixture.window.promptManager, workspaceSearchService: fixture.window.workspaceSearchService,
                        selectionCoordinator: fixture.window.selectionCoordinator, runtimeVM: AgentRuntimeSidebarViewModel(),
                        windowID: fixture.window.windowID, currentTabID: session.tabID,
                        resetTextFieldTrigger: resetTrigger, composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0)
                    ) }
                    let input = makeInput(.constant(false))
                    // Inspect the real InputBar body, not a copied picker action or preview helper.
                    // The mounted twin below differs only in its production-style reset backing.
                    let composer = try XCTUnwrap(findPickerView(in: input.body, as: AgentComposerView.self))
                    XCTAssertFalse(composer.actions.canSelectAgentInCurrentChat(.codexExec))
                    let destinationModel = AgentModel.gpt6SolHigh.rawValue
                    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.animationBehavior = .none
                    var inputAppeared = false
                    let composerBodiesBeforeMount = (AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int])?["ui.body.composer"] ?? 0
                    let host = NSHostingView(rootView: AnyView(
                        PickerResetBacking(content: makeInput)
                            .environment(\.agentModePerfRecorder, AppAgentModePerfRecorder())
                            .onAppear { inputAppeared = true }
                    ))
                    window.contentView = host
                    window.orderFront(nil)
                    host.layoutSubtreeIfNeeded()
                    defer {
                        if let sheet = window.attachedSheet { window.endSheet(sheet) }
                        window.orderOut(nil)
                        window.close()
                    }
                    // A real picker is used only after its composer has mounted. Observe that
                    // lifecycle boundary without priming a sheet or delaying production code.
                    try await AsyncTestWait.waitUntil("production InputBar appeared", timeout: 2) {
                        inputAppeared && host.window === window
                    }
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    try await AsyncTestWait.waitUntil("instrumented composer native editor mounted", timeout: 2) {
                        self.findPickerEditor(in: host)?.window === window
                    }
                    let settled = expectation(description: "Mounted composer render settles")
                    RunLoop.main.perform {
                        Task { @MainActor in
                            host.layoutSubtreeIfNeeded()
                            host.displayIfNeeded()
                            settled.fulfill()
                        }
                    }
                    await fulfillment(of: [settled], timeout: 2)
                    let composerBodiesBefore = (AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int])?["ui.body.composer"] ?? 0
                    XCTAssertGreaterThan(composerBodiesBefore, composerBodiesBeforeMount, "Mounting the real composer must increment the counter.")
                    let composerRevision = vm.ui.composer.revision
                    let publicationCount = 10
                    let countersBefore = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int] ?? [:]
                    let presentationBodiesBefore = countersBefore["ui.body.providerSwitchPresentation"] ?? 0
                    let chromeBodiesBefore = countersBefore["ui.body.providerSwitchChrome"] ?? 0
                    XCTAssertGreaterThan(presentationBodiesBefore, 0)
                    XCTAssertGreaterThan(chromeBodiesBefore, 0)
                    var sidebarPublications = 0
                    let sidebarObservation = vm.$sessionSidebarSearchText.dropFirst().sink { _ in sidebarPublications += 1 }
                    defer { sidebarObservation.cancel() }
                    for publication in 0 ..< publicationCount {
                        vm.sessionSidebarSearchText = "unrelated sidebar search \(publication)"
                        let rendered = expectation(description: "Sidebar publication \(publication) reaches hosted render")
                        RunLoop.main.perform {
                            Task { @MainActor in
                                host.layoutSubtreeIfNeeded()
                                host.displayIfNeeded()
                                rendered.fulfill()
                            }
                        }
                        await fulfillment(of: [rendered], timeout: 2)
                    }
                    let composerBodiesAfter = (AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int])?["ui.body.composer"] ?? 0
                    let countersAfter = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int] ?? [:]
                    let presentationBodiesAfter = countersAfter["ui.body.providerSwitchPresentation"] ?? 0
                    let chromeBodiesAfter = countersAfter["ui.body.providerSwitchChrome"] ?? 0
                    // This pins the observation boundary even when SwiftUI's equality path happens
                    // to suppress composer bodies. Re-observing the VM above content fails every time.
                    XCTAssertEqual(presentationBodiesAfter, presentationBodiesBefore, "Unrelated VM writes must not resubmit the composer container.")
                    XCTAssertGreaterThan(chromeBodiesAfter, chromeBodiesBefore, "The observed banner/sheet leaf must really receive the publications.")
                    XCTAssertEqual(sidebarPublications, publicationCount, "Distinct writes must really publish on the observed VM.")
                    XCTAssertEqual(vm.ui.composer.revision, composerRevision, "Sidebar searches must not change composer inputs.")
                    XCTContext.runActivity(named: "Unrelated VM publications: \(sidebarPublications); container: \(presentationBodiesBefore) → \(presentationBodiesAfter); chrome: \(chromeBodiesBefore) → \(chromeBodiesAfter); composer bodies: \(composerBodiesBefore) → \(composerBodiesAfter)") { _ in
                        XCTAssertEqual(composerBodiesAfter, composerBodiesBefore, "The observed presentation wrapper must preserve the equatable composer boundary.")
                    }
                    if !additionalWindow { await captureComposerLayoutsIfRequested(fixture: fixture, regular: makeInput) }
                    XCTAssertNil(window.attachedSheet)
                    let gate = SwitchGate()
                    vm.test_providerSwitchIdleProbe = { _ in await gate.wait() }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("picker.json") }
                    let observation = vm.$providerSwitchPreview.sink { XCTAssertNil($0) }
                    defer {
                        gate.open()
                        observation.cancel()
                    }
                    XCTAssertEqual(vm.currentTabID, session.tabID)
                    XCTAssertFalse(vm.ui.composer.props.areModelControlsDisabled)
                    composer.actions.selectAgentModel(.codexExec, destinationModel)
                    try await AsyncTestWait.waitUntil("mounted picker preparing") { gate.entered }
                    XCTAssertTrue(vm.providerSwitchIsCompletingInBackground(session))
                    XCTAssertNil(window.attachedSheet)
                    XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, workspaceID)
                    XCTAssertEqual(providerConstructions, 0)
                    let owner = try XCTUnwrap(vm.providerSwitchExactOwnerProbe)
                    await AgentSessionActor.run {
                        XCTAssertTrue(owner(session), "Missing source writer before switching, additionalWindow=\(additionalWindow)")
                        XCTAssertEqual(session.selectedAgent, .claudeCode)
                        XCTAssertEqual(session.selectedModelRaw, sourceModel)
                        XCTAssertEqual(session.currentRestorationBindingToken, binding)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                        XCTAssertNil(session.agentTask)
                        XCTAssertNil(session.activeRunOwnership)
                        XCTAssertNil(session.codexController)
                        XCTAssertNil(session.claudeController)
                    }
                    gate.open()
                    try await AsyncTestWait.waitUntil("mounted picker finished") { vm.providerSwitchPreparation == nil }
                    XCTAssertNil(window.attachedSheet)
                    XCTAssertNil(vm.providerSwitchBackgroundOutcome, "additionalWindow=\(additionalWindow) admission=\(vm.providerSwitchTransitionAdmission(session))")
                    XCTAssertTrue(vm.sessions[session.tabID] === session)
                    XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, workspaceID)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.currentRestorationBindingToken, binding)
                        XCTAssertEqual(session.selectedAgent, .codexExec)
                        XCTAssertEqual(session.selectedModelRaw, destinationModel)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    }
                    XCTAssertEqual(providerConstructions, 0)
                    observation.cancel()
                    let review = try XCTUnwrap(vm.requestProviderSwitchBannerAction(forTabID: session.tabID, discard: false))
                    let reviewed = await review.value
                    XCTAssertTrue(reviewed)
                    try await AsyncTestWait.waitUntil("explicit Review presents in the composer window", timeout: 2) {
                        window.attachedSheet != nil && vm.providerSwitchPreview?.building == false
                    }
                    XCTAssertEqual(vm.providerSwitchPreview?.destination, .codexExec)
                    vm.cancelProviderSwitchPreview()
                    try await AsyncTestWait.waitUntil("production picker Review closes", timeout: 2) {
                        vm.providerSwitchPreview == nil && window.attachedSheet == nil
                    }
                } catch {
                    for fixture in fixtures.reversed() {
                        await cleanup(fixture)
                    }
                    throw error
                }
                for fixture in fixtures.reversed() {
                    await cleanup(fixture)
                }
            }
        }

        func testMountedComposerKeepsNativeEditorAcrossSessionLookupTransitions() async throws {
            _ = NSApplication.shared
            var providerConstructions = 0
            let fixture = try await makeFixture(pickerProviderConstruction: { providerConstructions += 1 })
            do {
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_removeSession(tabID: session.tabID)
                XCTAssertNil(vm.sessions[session.tabID])
                let input = AgentInputBar(
                    agentModeVM: vm, composerUI: vm.ui.composer, statusPillsUI: vm.ui.statusPills,
                    oracleViewModel: fixture.window.oracleViewModel,
                    promptManager: fixture.window.promptManager, workspaceSearchService: fixture.window.workspaceSearchService,
                    selectionCoordinator: fixture.window.selectionCoordinator, runtimeVM: AgentRuntimeSidebarViewModel(),
                    windowID: fixture.window.windowID, currentTabID: session.tabID,
                    resetTextFieldTrigger: .constant(false), composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0)
                )
                // Render the actual body at each lookup boundary with the same cached composer
                // props/tab ID. Draft restoration may materialize a runtime during mounting.
                let host = NSHostingView(rootView: AnyView(input.body))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.animationBehavior = .none
                window.contentView = host
                window.orderFront(nil)
                defer { window.orderOut(nil)
                    window.close()
                }
                try await AsyncTestWait.waitUntil("production composer native editor mounted", timeout: 2) {
                    self.findPickerEditor(in: host)?.window === window
                }
                let originalEditor = try XCTUnwrap(findPickerEditor(in: host))
                for sessionPresent in [true, false, true] {
                    if sessionPresent { await vm.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: session) }
                    else { vm.test_removeSession(tabID: session.tabID) }
                    XCTAssertEqual(vm.sessions[session.tabID] != nil, sessionPresent)
                    host.rootView = AnyView(input.body)
                    let rendered = expectation(description: "Session lookup render reaches hosted composer")
                    RunLoop.main.perform {
                        Task { @MainActor in
                            host.layoutSubtreeIfNeeded()
                            host.displayIfNeeded()
                            rendered.fulfill()
                        }
                    }
                    await fulfillment(of: [rendered], timeout: 2)
                    let editor = try XCTUnwrap(findPickerEditor(in: host))
                    XCTAssertTrue(editor === originalEditor, "Session lookup presence=\(sessionPresent) must not replace the native composer")
                    XCTAssertTrue(editor.window === window)
                    XCTAssertNil(window.attachedSheet, "Absent preview must never present, including nil session/nil preview")
                    XCTAssertNil(vm.providerSwitchPreview)
                    XCTAssertEqual(providerConstructions, 0)
                }
            } catch {
                await cleanup(fixture)
                throw error
            }
            await cleanup(fixture)
        }

        private func findPickerEditor(in view: NSView) -> AttachmentAwareTextView? {
            if let editor = view as? AttachmentAwareTextView { return editor }
            for child in view.subviews {
                if let editor = findPickerEditor(in: child) { return editor }
            }
            return nil
        }

        /// Match AgentModeView's state-backed reset binding, not an untracked constant location.
        private struct PickerResetBacking<Content: View>: View {
            let content: (Binding<Bool>) -> Content
            private var resetTextFieldTrigger = State(initialValue: false)

            init(content: @escaping (Binding<Bool>) -> Content) {
                self.content = content
            }

            var body: some View {
                content(resetTextFieldTrigger.projectedValue)
            }
        }

        private func findPickerView<T>(in value: Any, as type: T.Type, depth: Int = 0) -> T? {
            if let result = value as? T { return result }
            guard depth < 12 else { return nil }
            let mirror = Mirror(reflecting: value)
            guard mirror.displayStyle != .class else { return nil }
            for child in mirror.children {
                if let result = findPickerView(in: child.value, as: type, depth: depth + 1) { return result }
            }
            return nil
        }

        /// Opt-in local evidence only: no capture API or alternate composer in production.
        /// Remove REQUEST after the coordinated run; ordinary CI never writes these images.
        private func captureComposerLayoutsIfRequested(fixture: Fixture, regular: @escaping (Binding<Bool>) -> AgentInputBar) async {
            let directory = URL(fileURLWithPath: "/private/tmp/cc-composer-visual-20261113", isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("REQUEST").path) else { return }
            let vm = fixture.viewModel
            let session = fixture.sourceSession
            let heldSessions = Set(vm.sessions.keys)
            let api = fixture.window.apiSettingsViewModel
            let previousConnected = api.isClaudeCodeConnected
            let previousStatus = api.claudeCodeCLIStatus
            let previousDraft = await AgentSessionActor.run { vm.test_drafts.text(for: session.tabID) }
            let sampleText = "Visual layout fixture"
            defer {
                api.isClaudeCodeConnected = previousConnected
                api.test_setClaudeCodeCLIStatus(previousStatus)
                vm.storeDraftText(for: session.tabID, previousDraft)
                vm.syncComposerUIState()
            }
            do {
                // Use the same canonical fake availability as the native Send fixture, not
                // a disconnected-provider projection that hides the real footer controls.
                api.isClaudeCodeConnected = true
                api.test_setClaudeCodeCLIStatus(.binaryPresent)
                try await AsyncTestWait.waitUntil("visual fixture provider available", timeout: 2) {
                    vm.agentAvailabilityContext.claudeCodeAvailable && vm.hasAvailableAgentProviders
                }
                vm.storeDraftText(for: session.tabID, sampleText)
                vm.syncComposerUIState()
                let subject = AgentComposerSubject.tab(session.tabID)
                let ui = AgentComposerUIStore(props: AgentComposerProjection.props(vm: vm, subject: subject))
                let pills = AgentStatusPillsUIStore()
                pills.update(vm.makeStatusPillsSnapshot(subject: subject))
                let hosted: (Binding<Bool>) -> AgentInputBar = { reset in
                    AgentInputBar(
                        agentModeVM: vm, composerUI: ui, statusPillsUI: pills,
                        oracleViewModel: fixture.window.oracleViewModel,
                        promptManager: fixture.window.promptManager, workspaceSearchService: fixture.window.workspaceSearchService,
                        selectionCoordinator: fixture.window.selectionCoordinator, runtimeVM: vm.ui.runtimeMetrics.runtimeVM,
                        windowID: fixture.window.windowID, currentTabID: session.tabID, subject: subject,
                        actionsOverride: AgentComposerActions.make(vm: vm, subject: subject, composerUI: ui, windowID: fixture.window.windowID),
                        projectChip: AnyView(Text("Fixture project")),
                        resetTextFieldTrigger: reset, composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0)
                    )
                }
                for width in [CGFloat(900), CGFloat(1710)] {
                    let suffix = "-\(Int(width))"
                    try await writeComposerBitmap(name: "regular" + suffix, width: width, content: PickerResetBacking(content: regular), directory: directory)
                    try await writeComposerBitmap(name: "hosted" + suffix, width: width, content: PickerResetBacking(content: hosted), directory: directory)
                }
                XCTAssertEqual(Set(vm.sessions.keys), heldSessions, "Capturing presentation must never materialize a session or another writer")
            } catch {
                print("CC_VISUAL_SNAPSHOT_UNAVAILABLE: \(error.localizedDescription)")
            }
        }

        private func writeComposerBitmap(name: String, width: CGFloat, content: some View, directory: URL) async throws {
            let frame = NSRect(x: -10000, y: -10000, width: width, height: 320)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            let host = NSHostingView(rootView: content.frame(width: width, height: 320, alignment: .bottom))
            host.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil)
                window.close()
            }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await AsyncTestWait.waitUntil("visual composer editor mounted", timeout: 2) { self.findPickerEditor(in: host)?.window === window }
            let settled = expectation(description: "Visual layout settles")
            RunLoop.main.perform {
                Task { @MainActor in
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    settled.fulfill()
                }
            }
            await fulfillment(of: [settled], timeout: 2)
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw NSError(domain: "CCVisualFixture", code: 1) }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NSError(domain: "CCVisualFixture", code: 2) }
            try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
            let metadata: [String: Any] = ["width": bitmap.pixelsWide, "height": bitmap.pixelsHigh, "logicalWidth": width, "theme": "darkAqua", "sharedComposer": true, "connectedClaudeFixture": true, "matchingDraftText": true]
            try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]).write(to: directory.appendingPathComponent(name + ".json"), options: .atomic)
            print("CC_VISUAL_SNAPSHOT: \(name) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
        }

        @MainActor
        private final class SwitchGate {
            private var released = false
            private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
            private(set) var entries = 0
            private(set) var returns = 0
            var entered: Bool {
                entries > 0
            }

            /// Completion includes cancellation of an individual waiter.
            var returned: Bool {
                returns > 0
            }

            var waiting: Int {
                waiters.count
            }

            func wait() async {
                entries += 1
                if !released {
                    let id = UUID()
                    let (stream, continuation) = AsyncStream<Void>.makeStream()
                    waiters[id] = continuation
                    for await _ in stream {}
                    waiters.removeValue(forKey: id)
                }
                returns += 1
            }

            func open() {
                released = true
                let pending = Array(waiters.values)
                waiters.removeAll()
                for waiter in pending {
                    waiter.finish()
                }
            }
        }

        func testSwitchGateCancellationDoesNotReleaseOtherWaiters() async throws {
            let gate = SwitchGate()
            let first = Task { await gate.wait() }
            let second = Task { await gate.wait() }
            defer { gate.open()
                first.cancel()
                second.cancel()
            }
            try await AsyncTestWait.waitUntil("both independent gate waiters entered") { gate.waiting == 2 }
            first.cancel()
            await first.value
            XCTAssertEqual(gate.returns, 1)
            XCTAssertEqual(gate.waiting, 1)
            gate.open()
            await second.value
            await gate.wait()
            XCTAssertEqual(gate.returns, 3)
            XCTAssertEqual(gate.waiting, 0)
        }

        func testSwitchPreviewExpiryAndCloseFenceLateCatalogPublication() async throws {
            for close in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let catalog = vm.test_providerSwitchSkillCatalog
                    vm.storeDraftText(for: fixture.sourceSession.tabID, "/fixture-skill preview lookup requires skill discovery")
                    let discovery = SwitchGate()
                    let deadline = SwitchGate()
                    await AgentSessionActor.run {
                        catalog.test_beforePublish = { await discovery.wait() }
                        catalog.markDirty(reason: "exercise preview discovery publication")
                    }
                    vm.test_providerSwitchDeadlineGates[.previewAugmentation] = { await deadline.wait() }
                    defer {
                        discovery.open()
                        deadline.open()
                    }
                    do {
                        let build = Task { await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: fixture.sourceSession.tabID) }
                        try await AsyncTestWait.waitUntil("preview catalog discovery suspended") { discovery.entered }
                        if close {
                            vm.cancelProviderSwitchPreview()
                        }
                        deadline.open()
                        _ = await build.value
                        if close {
                            XCTAssertNil(vm.providerSwitchPreview)
                        } else {
                            XCTAssertFalse(try XCTUnwrap(vm.providerSwitchPreview).building)
                            XCTAssertNotNil(vm.providerSwitchPreview?.failure)
                            XCTAssertTrue(vm.providerSwitchPreview?.choices.isEmpty == true)
                        }
                        discovery.open()
                        try await AsyncTestWait.waitUntil("late discovery drained") { discovery.returned }
                        if close {
                            XCTAssertNil(vm.providerSwitchPreview)
                        } else {
                            XCTAssertTrue(vm.providerSwitchPreview?.choices.isEmpty == true)
                        }
                        await AgentSessionActor.run { catalog.test_beforePublish = nil }
                    } catch {
                        await AgentSessionActor.run { catalog.test_beforePublish = nil }
                        throw error
                    }
                }
            }
        }

        func testSwitchIdleDeadlineReleasesGenerateAndApplyWithoutLateMutation() async throws {
            for generate in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let probe = SwitchGate()
                    let deadline = SwitchGate()
                    vm.test_providerSwitchIdleProbe = { _ in await probe.wait() }
                    vm.test_providerSwitchDeadlineGates[.idleProbe] = { await deadline.wait() }
                    var retirements = 0
                    vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                    let (rows, original) = await AgentSessionActor.run {
                        (session.items.map(\.id), session.selectedAgent)
                    }
                    defer {
                        probe.open()
                        deadline.open()
                    }
                    let operation = Task {
                        if generate {
                            await vm.generateProviderSwitchHandover(id)
                            return false
                        }
                        return await vm.applyProviderSwitch(id)
                    }
                    try await AsyncTestWait.waitUntil("idle probe suspended") { probe.entered }
                    deadline.open()
                    let result = await operation.value
                    XCTAssertFalse(result)
                    XCTAssertNil(vm.providerSwitchMutation)
                    XCTAssertNotNil(vm.providerSwitchPreview?.failure)
                    await AgentSessionActor.run {
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        XCTAssertEqual(session.items.map(\.id), rows)
                    }
                    probe.open()
                    try await AsyncTestWait.waitUntil("late idle probe drained") { probe.returned }
                    XCTAssertEqual(retirements, 0)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, original)
                        XCTAssertEqual(session.items.map(\.id), rows)
                    }
                }
            }
        }

        func testSwitchCloseBeforeDetachCancelsAndDoesNotRestoreForeignChanges() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let probe = SwitchGate()
                vm.test_providerSwitchIdleProbe = { _ in await probe.wait() }
                defer { probe.open() }
                var retirements = 0
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                let operation = Task { await vm.applyProviderSwitch(id) }
                try await AsyncTestWait.waitUntil("apply preparing") { probe.entered }
                await AgentSessionActor.run { session.codexRolloutPath = "/foreign/change" }
                vm.cancelProviderSwitchPreview()
                XCTAssertNil(vm.providerSwitchPreview)
                try await AsyncTestWait.waitUntil("preparing mutation cancelled while probe is held") {
                    vm.providerSwitchMutation == nil
                }
                XCTAssertNil(vm.providerSwitchMutation)
                probe.open()
                let result = await operation.value
                XCTAssertFalse(result)
                XCTAssertEqual(retirements, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.codexRolloutPath, "/foreign/change")
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                }
            }
        }

        func testSwitchCloseAfterDetachCompletesAndLateTailCannotOverwriteSuccessor() async throws {
            for expires in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run { session.codexComputerUseArmingRequestID = UUID() }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let tail = SwitchGate()
                    let deadline = SwitchGate()
                    vm.test_providerSwitchRetirement = { _ in await tail.wait() }
                    vm.test_providerSwitchDeadlineGates[.retirementTail] = { await deadline.wait() }
                    defer {
                        tail.open()
                        deadline.open()
                    }
                    var saves = 0
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        return fixture.rootURL.appendingPathComponent("switch.json")
                    }
                    let operation = Task { await vm.applyProviderSwitch(id) }
                    try await AsyncTestWait.waitUntil("detached tail suspended") { tail.entered }
                    XCTAssertEqual(vm.providerSwitchMutation?.phase, .detached)
                    await AgentSessionActor.run {
                        XCTAssertNil(session.codexComputerUseArmingRequestID)
                    }
                    vm.storeDraftText(for: session.tabID, "draft edited after detach")
                    vm.cancelProviderSwitchPreview()
                    XCTAssertTrue(vm.providerSwitchIsCompletingInBackground(session))
                    try await AgentSessionActor.run {
                        XCTAssertNotNil(session.activeComposerSubmitAttempt)
                        let host = vm.test_runtimeHost
                        host.w25_refreshSnapshotCache(for: session)
                        let cache = try XCTUnwrap(host.w25_cachedProviderSwitchTab(for: session.tabID))
                        XCTAssertNil(cache.previewDestinationForInstructions)
                        XCTAssertFalse(cache.instructionsForCurrentAgent.isEmpty)
                        XCTAssertFalse(cache.provenanceForCurrentAgent.isEmpty)
                    }
                    if expires {
                        deadline.open()
                    } else {
                        tail.open()
                    }
                    let result = await operation.value
                    XCTAssertTrue(result)
                    XCTAssertEqual(saves, 1)
                    XCTAssertNil(vm.providerSwitchMutation)
                    XCTAssertNil(vm.providerSwitchPreview)
                    XCTAssertNil(vm.providerSwitchBackgroundOutcome)
                    let slot = await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, .openCode)
                        XCTAssertEqual(session.draftText, "draft edited after detach")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        session.providerSessionID = "successor"
                        return session.pendingHandoff
                    }
                    tail.open()
                    try await AsyncTestWait.waitUntil("late detached cleanup returned") { tail.returned }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.providerSessionID, "successor")
                        XCTAssertEqual(session.pendingHandoff, slot)
                    }
                }
            }
        }

        func testSwitchCloseDuringRequiredSaveKeepsSingleWriterAndClaim() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let writer = SwitchGate()
                defer { writer.open() }
                var writes = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    writes += 1
                    await writer.wait()
                    return fixture.rootURL.appendingPathComponent("saved.json")
                }
                let operation = Task { await vm.applyProviderSwitch(id) }
                try await AsyncTestWait.waitUntil("required writer suspended") { writer.entered }
                vm.cancelProviderSwitchPreview()
                XCTAssertNil(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchMutation?.phase, .staged)
                XCTAssertTrue(vm.providerSwitchIsCompletingInBackground(session))
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.activeComposerSubmitAttempt)
                }
                XCTAssertNil(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session))
                let competing = await vm.openProviderSwitchPreview(agent: .openCode, model: "other", tabID: session.tabID)
                XCTAssertNil(competing)
                XCTAssertEqual(writes, 1)
                writer.open()
                let result = await operation.value
                XCTAssertTrue(result)
                XCTAssertEqual(writes, 1)
                await AgentSessionActor.run {
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                }
                XCTAssertNil(vm.providerSwitchMutation)
            }
        }

        func testSwitchCloseSerializesCompetingUserSaveBehindRequiredWriter() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let writer = SwitchGate()
                defer { writer.open() }
                var writes = 0
                var activeWriters = 0
                var maximumWriters = 0
                var savedNames: [String] = []
                vm.test_setAgentSessionSaver { saved, _, _ in
                    writes += 1
                    activeWriters += 1
                    maximumWriters = max(maximumWriters, activeWriters)
                    defer { activeWriters -= 1 }
                    savedNames.append(saved.name)
                    await writer.wait()
                    return fixture.rootURL.appendingPathComponent("serialized.json")
                }
                let operation = Task { await vm.applyProviderSwitch(id) }
                try await AsyncTestWait.waitUntil("required writer held") { writer.entered }
                vm.cancelProviderSwitchPreview()
                vm.renameSession(tabID: session.tabID, to: "User title while writer is held")
                await vm.test_waitForPendingRenames()
                let userSave = try await AgentSessionActor.run { try XCTUnwrap(session.saveDebounceTask) }
                await userSave.value
                XCTAssertEqual(writes, 1, "The user save must defer, not enter another writer")
                XCTAssertEqual(activeWriters, 1)
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.activeComposerSubmitAttempt)
                }
                XCTAssertEqual(vm.providerSwitchMutation?.phase, .staged)
                writer.open()
                let applied = await operation.value
                XCTAssertFalse(applied, "A changed committing snapshot retains the existing may-commit failure policy")
                let resumedSave = await AgentSessionActor.run { session.saveDebounceTask }
                await resumedSave?.value
                XCTAssertEqual(writes, 2, "The existing user request resumes once after the required writer returns")
                XCTAssertEqual(maximumWriters, 1)
                XCTAssertEqual(savedNames.last, "User title while writer is held")
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                }
                XCTAssertNotNil(vm.providerSwitchBackgroundOutcome)
            }
        }

        func testSwitchCloseAndTabChangeKeepOtherTabsPresentationOwned() async throws {
            for beforeWriteFailure in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let source = fixture.sourceSession
                    let sourceAgent = await AgentSessionActor.run { source.selectedAgent }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: source.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let tail = SwitchGate()
                    defer { tail.open() }
                    do {
                        vm.test_providerSwitchRetirement = { _ in await tail.wait() }
                        vm.test_providerSwitchBeforeSave = { session in
                            if beforeWriteFailure { session.isInstallingHandoffWorktreeBindings = true }
                        }
                        vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("inactive-source.json") }
                        let operation = Task { await vm.applyProviderSwitch(id) }
                        try await AsyncTestWait.waitUntil("source retired with sheet still open") { tail.entered }
                        vm.cancelProviderSwitchPreview()
                        _ = await fixture.window.promptManager.createBlankComposeTab()
                        let otherID = try XCTUnwrap(vm.currentTabID)
                        XCTAssertNotEqual(otherID, source.tabID)
                        let other = await vm.session(for: otherID)
                        let (marker, otherSave) = await AgentSessionActor.run {
                            other.selectedAgent = .codexExec
                            XCTAssertNotEqual(other.selectedAgent, sourceAgent)
                            let marker = AgentChatItem.user("Other tab remains visible", sequenceIndex: other.nextSequenceIndex)
                            other.appendItem(marker)
                            return (marker, other.saveDebounceTask)
                        }
                        // Finish this new tab's own first-save binding transition before comparing
                        // its presentation across the still-suspended source transaction.
                        await otherSave?.value
                        vm.updateBindingsFromSession(other)
                        try await AsyncTestWait.waitUntil("other tab presentation updates") {
                            vm.activeTranscriptPresentation.tabID == otherID
                                && vm.activeTranscriptPresentation.visibleRows.map(\.id) == [marker.id]
                        }
                        let presentation = vm.activeTranscriptPresentation
                        XCTAssertEqual(presentation.tabID, otherID)
                        XCTAssertEqual(presentation.visibleRows.map(\.id), [marker.id])
                        tail.open()
                        let applied = await operation.value
                        XCTAssertEqual(applied, !beforeWriteFailure)
                        let (otherAgent, otherModel, otherBinding) = await AgentSessionActor.run {
                            XCTAssertEqual(source.selectedAgent, beforeWriteFailure ? sourceAgent : .openCode)
                            XCTAssertEqual(source.pendingHandoff.providerSwitchDelivery, beforeWriteFailure ? nil : .ready)
                            XCTAssertEqual(other.items.last?.text, "Other tab remains visible")
                            XCTAssertNil(source.activeComposerSubmitAttempt)
                            return (other.selectedAgent, other.selectedModelRaw, other.authoritativeHydratedBinding)
                        }
                        XCTAssertEqual(vm.currentTabID, otherID)
                        XCTAssertEqual(vm.selectedAgent, otherAgent)
                        XCTAssertEqual(vm.selectedModelRaw, otherModel)
                        XCTAssertEqual(vm.activeTranscriptPresentation.tabID, otherID)
                        XCTAssertEqual(vm.activeTranscriptPresentation.visibleRows, presentation.visibleRows)
                        XCTAssertEqual(vm.activeTranscriptPresentation.workingRows, presentation.workingRows)
                        XCTAssertEqual(vm.activeTranscriptPresentation.visibleBlocks, presentation.visibleBlocks)
                        XCTAssertEqual(vm.activeTranscriptPresentation.workingBlocks, presentation.workingBlocks)
                        XCTAssertEqual(vm.activeTranscriptPresentation.hydratedPersistentBinding, otherBinding)
                        await AgentSessionActor.run { source.isInstallingHandoffWorktreeBindings = false }
                    } catch {
                        await AgentSessionActor.run { source.isInstallingHandoffWorktreeBindings = false }
                        throw error
                    }
                }
            }
        }

        func testSwitchClosedSheetSaveFailurePreservesBeforeWritePolicyWithoutErrorRows() async throws {
            enum Fault: Error { case mayCommit }
            for beforeWrite in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (source, errors) = await AgentSessionActor.run {
                        let source = session.selectedAgent
                        session.providerSessionID = "source-reference"
                        return (source, session.items.count(where: { $0.kind == .error }))
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    vm.test_providerSwitchRetirement = { _ in
                        await MainActor.run { vm.cancelProviderSwitchPreview() }
                    }
                    vm.test_providerSwitchBeforeSave = { outgoing in
                        if beforeWrite {
                            outgoing.isInstallingHandoffWorktreeBindings = true
                        }
                    }
                    vm.test_setAgentSessionSaver { _, _, _ in throw Fault.mayCommit }
                    let result = await vm.applyProviderSwitch(id)
                    XCTAssertFalse(result)
                    XCTAssertNotNil(vm.providerSwitchBackgroundOutcome)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.items.count(where: { $0.kind == .error }), errors)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        XCTAssertEqual(session.selectedAgent, beforeWrite ? source : .openCode)
                        XCTAssertEqual(session.providerSessionID, beforeWrite ? "source-reference" : nil)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, beforeWrite ? nil : .ready)
                        session.isInstallingHandoffWorktreeBindings = false
                    }
                }
            }
        }

        func testProviderSwitchHandoverKeepsLiteralSkillText() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                let directory = fixture.rootURL.appendingPathComponent(".agents/skills/literal", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let skillBody = "SKILL_EXPANSION_MUST_NOT_REPLACE_LITERAL_TEXT"
                try "---\nname: literal\ndescription: Fixture\n---\n\(skillBody)".write(to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
                try await installSwitch(fixture)
                let approved = "/literal reviewed brief"
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("literal-switch.json") }
                try await onSessionActor {
                    guard case let .success(expanded) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: approved),
                          let expanded else { return XCTFail("Ordinary skill input must be admitted") }
                    XCTAssertTrue(expanded.augmentedInput.contains(skillBody), "Control must exercise real skill expansion")

                    guard case let .success(literal) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: approved, skipsSlashExpansion: true),
                          let literal else { return XCTFail("Literal input must be admitted") }
                    XCTAssertTrue(literal.augmentedInput.contains(approved))
                    XCTAssertFalse(literal.augmentedInput.contains(skillBody))
                    let preparedHandover = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(literal, session: session, stopFence: .init(session: session))
                    let handover = try XCTUnwrap(preparedHandover)
                    XCTAssertTrue(handover.user.contains(approved))
                    XCTAssertFalse(handover.user.contains(skillBody))
                }
            }
        }

        func testProviderSwitchInputCannotCrossWriterIncarnationsDuringSkillDiscovery() async throws {
            for retire in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                    }
                    try await installSwitch(fixture)
                    let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                    let resolvedCommand = try await vm.runtimeCommand(sessionID: sessionID)
                    let command = try XCTUnwrap(resolvedCommand)
                    let gate = SwitchGate()
                    let (before, items, catalog) = await AgentSessionActor.run {
                        let catalog = vm.test_linkExecution.commands.input.skillCatalog
                        catalog.markDirty()
                        catalog.test_beforePublish = { await gate.wait() }
                        return (session.pendingHandoff, session.items, catalog)
                    }
                    defer { gate.open() }
                    do {
                        let task = Task {
                            await onSessionActor {
                                await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "/fixture-skill switched input")
                            }
                        }
                        do {
                            try await AsyncTestWait.waitUntil("runtime input reaches real skill discovery") { gate.entered }
                        } catch {
                            gate.open()
                            _ = await task.value
                            throw error
                        }
                        await AgentSessionActor.run {
                            let scope = command.writer.scope
                            if retire {
                                scope.beginRetirement()
                            } else {
                                let binding = session.currentRestorationBindingToken
                                let sessions = scope.sessions
                                var withoutOrigin = sessions
                                withoutOrigin.removeValue(forKey: session.tabID)
                                scope.replaceSessions(withoutOrigin)
                                scope.replaceSessions(sessions)
                                XCTAssertEqual(session.currentRestorationBindingToken, binding)
                            }
                            XCTAssertFalse(command.isCurrent)
                        }
                        gate.open()
                        guard case .failure(.targetStopped) = await task.value else {
                            await AgentSessionActor.run { catalog.test_beforePublish = nil }
                            return XCTFail("Stale provider-switch input must not mint a preparation")
                        }
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingHandoff, before)
                            XCTAssertEqual(session.items, items)
                            XCTAssertNil(session.activeRunOwnership)
                            catalog.test_beforePublish = nil
                        }
                    } catch {
                        await AgentSessionActor.run { catalog.test_beforePublish = nil }
                        throw error
                    }
                }
            }
        }

        private func configureExplicitPolicyProvider(_ fixture: Fixture) async {
            fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
            await AgentSessionActor.run {
                fixture.sourceSession.selectedAgent = .openCode
                fixture.sourceSession.selectedModelRaw = "unknown-window"
            }
            XCTAssertTrue(fixture.viewModel.agentAvailabilityContext.openCodeAvailable)
        }

        private func explicitPolicyAttachments(_ fixture: Fixture, failure: String) async throws -> [AgentTaggedFileAttachment] {
            await configureExplicitPolicyProvider(fixture)
            let count = failure == "files" ? 7 : 1
            let paths = (0 ..< count).map { fixture.rootURL.appendingPathComponent("policy-\(failure)-\($0).txt") }
            if failure != "missing" {
                for path in paths {
                    let content = failure == "tokens" ? String(repeating: "large attached content ", count: 20000) : "attached content"
                    try content.write(to: path, atomically: true, encoding: .utf8)
                }
            }
            return paths.map { .init(relativePath: $0.path, displayName: $0.lastPathComponent) }
        }

        func testExplicitTaggedFileLimitsBlockInteractiveSendWithoutConsumingComposer() async throws {
            for failure in ["files", "tokens"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run { session.selectedAgent = .openCode }
                    let attachments = try await explicitPolicyAttachments(fixture, failure: failure)
                    let (rows, workflow) = await AgentSessionActor.run {
                        session.pendingTaggedFileAttachments = attachments
                        session.selectedWorkflow = .init(customID: UUID(), displayName: "Retained")
                        return (session.items, session.selectedWorkflow)
                    }
                    vm.storeDraftText(for: session.tabID, "keep draft")
                    let claim = try await composerClaim(fixture, text: "keep draft")
                    let result = await vm.executeComposerSubmitAttempt(text: "keep draft", claim: claim)
                    guard case let .blocked(message) = result else { return XCTFail("Explicit \(failure) limit must block") }
                    XCTAssertTrue(message.contains(failure == "files" ? "5-file" : "12000-token"), message)
                    for attachment in failure == "files" ? Array(attachments.suffix(2)) : attachments {
                        XCTAssertTrue(message.contains(attachment.displayName), message)
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.draftText, "keep draft")
                        XCTAssertEqual(session.selectedWorkflow, workflow)
                        XCTAssertEqual(session.pendingTaggedFileAttachments, attachments)
                        XCTAssertEqual(session.items, rows)
                    }
                }
            }
        }

        func testUnattendedExplicitTaggedFileLimitsWarnInsteadOfBlocking() async throws {
            for failure in ["files", "tokens"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run { session.selectedAgent = .openCode }
                    let attachments = try await explicitPolicyAttachments(fixture, failure: failure)
                    var sent: String?
                    vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { sent = user } }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("limits.json") }
                    _ = await vm.startAgentRun(tabID: session.tabID, initialMessage: "unattended task", taggedFileAttachments: attachments)
                    let text = try XCTUnwrap(sent)
                    XCTAssertTrue(text.contains(failure == "files" ? "5-file" : "12000-token"), text)
                    let notice = try await AgentSessionActor.run {
                        try XCTUnwrap(session.items.first { $0.kind == .system && $0.text.contains("could not be included") })
                    }
                    for attachment in failure == "files" ? Array(attachments.suffix(2)) : attachments {
                        XCTAssertTrue(text.contains(attachment.displayName), text)
                        XCTAssertTrue(notice.text.contains(attachment.displayName), notice.text)
                    }
                }
            }
        }

        func testSuccessfulInteractiveTaggedFileSendUsesPreparedBytesAfterDeletion() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run { session.selectedAgent = .openCode }
                await configureExplicitPolicyProvider(fixture)
                let file = fixture.rootURL.appendingPathComponent("prepared.txt")
                let content = "Captured file bytes survive deletion before provider dispatch."
                try content.write(to: file, atomically: true, encoding: .utf8)
                let attachment = AgentTaggedFileAttachment(relativePath: file.path, displayName: file.lastPathComponent)
                await AgentSessionActor.run {
                    session.pendingTaggedFileAttachments = [attachment]
                    session.selectedWorkflow = .init(customID: UUID(), displayName: "Workflow")
                }
                vm.storeDraftText(for: session.tabID, "inspect")
                var prepared = false
                vm.test_afterExplicitTaggedFilePreparation = { _ in
                    prepared = true
                    try? FileManager.default.removeItem(at: file)
                }
                var sent: String?
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { sent = user } }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("prepared.json") }
                let claim = try await composerClaim(fixture, text: "inspect")
                let result = await vm.executeComposerSubmitAttempt(text: "inspect", claim: claim)
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("prepared attachment dispatch") { sent != nil }
                let text = try XCTUnwrap(sent)
                XCTAssertTrue(prepared)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                XCTAssertTrue(text.contains(content), text)
                XCTAssertEqual(text.components(separatedBy: "<file_contents>").count - 1, 1)
                XCTAssertFalse(text.contains("could not be included"), text)
                await AgentSessionActor.run {
                    XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
                    XCTAssertNil(session.selectedWorkflow)
                    XCTAssertEqual(session.draftText, "")
                    XCTAssertEqual(session.items.last(where: { $0.kind == .user })?.taggedFileAttachments, [attachment])
                }
            }
        }

        func testStopAfterTaggedFilePreparationCannotMutateComposerOrSend() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run { session.selectedAgent = .openCode }
                let attachments = try await explicitPolicyAttachments(fixture, failure: "valid")
                let rows = await AgentSessionActor.run {
                    session.pendingTaggedFileAttachments = attachments
                    return session.items
                }
                vm.storeDraftText(for: session.tabID, "retained")
                var starts = 0
                vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                var prepared = false
                vm.test_afterExplicitTaggedFilePreparation = { outgoing in
                    prepared = true
                    await AgentSessionActor.run { outgoing.stopState.invalidateScheduledStarts() }
                }
                let claim = try await composerClaim(fixture, text: "retained")
                let result = await vm.executeComposerSubmitAttempt(text: "retained", claim: claim)
                guard case .blocked = result else { return XCTFail("Stop must fence prepared input") }
                XCTAssertTrue(prepared, "This test must reach attachment admission before Stop")
                XCTAssertEqual(starts, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.draftText, "retained")
                    XCTAssertEqual(session.pendingTaggedFileAttachments, attachments)
                    XCTAssertEqual(session.items, rows)
                }
            }
        }

        func testSynchronousExplicitAttachmentRefusalRestoresClearedDraftWithoutDuplicatingRetainedDraft() async throws {
            let rawDraft = "  keep exact rejected draft  "
            for currentDraft in [rawDraft, "", "newer typing"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let attachments = try await explicitPolicyAttachments(fixture, failure: "missing")
                    let (workflow, rows) = await AgentSessionActor.run {
                        session.pendingTaggedFileAttachments = attachments
                        session.selectedWorkflow = .init(customID: UUID(), displayName: "Retained")
                        return (session.selectedWorkflow, session.items)
                    }
                    vm.storeDraftText(for: session.tabID, rawDraft)
                    let submitResult = await vm.submitUserTurn(text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines), tabID: session.tabID, rawDraftText: rawDraft)
                    XCTAssertEqual(submitResult, .submitted)
                    // Legacy synchronous ingress acknowledges scheduling before admission runs.
                    vm.storeDraftText(for: session.tabID, currentDraft)
                    try await AsyncTestWait.waitUntil("explicit attachment refusal notice") { vm.draftRestorationEvent != nil }
                    let expected = currentDraft == rawDraft || currentDraft.isEmpty ? rawDraft : rawDraft + "\n" + currentDraft
                    XCTAssertTrue(vm.draftRestorationEvent?.message.contains("could not be included") == true)
                    await AgentSessionActor.run {
                        XCTAssertEqual(vm.test_drafts.text(for: session.tabID), expected)
                        XCTAssertEqual(session.pendingTaggedFileAttachments, attachments)
                        XCTAssertEqual(session.selectedWorkflow, workflow)
                        XCTAssertEqual(session.items, rows)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testExplicitTaggedFileFailureBlocksInteractiveSendWithoutChangingComposerOrRows() async throws {
            for switching in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await configureExplicitPolicyProvider(fixture)
                    if switching { try await installSwitch(fixture) }
                    let attachment = AgentTaggedFileAttachment(relativePath: fixture.rootURL.appendingPathComponent("missing.txt").path, displayName: "missing.txt")
                    let (rows, workflow, handoff) = await AgentSessionActor.run {
                        session.pendingTaggedFileAttachments = [attachment]
                        session.selectedWorkflow = .init(customID: UUID(), displayName: "Keep workflow")
                        return (session.items, session.selectedWorkflow, session.pendingHandoff)
                    }
                    vm.storeDraftText(for: session.tabID, "keep my draft")
                    var starts = 0
                    vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                    let claim = try await composerClaim(fixture, text: "keep my draft")
                    let result = await vm.executeComposerSubmitAttempt(text: "keep my draft", claim: claim)
                    guard case let .blocked(message) = result else { return XCTFail("Missing explicit attachment must block, switching=\(switching)") }
                    XCTAssertTrue(message.contains("missing.txt"), message)
                    XCTAssertTrue(message.contains("could not be included"), message)
                    XCTAssertEqual(starts, 0)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.draftText, "keep my draft")
                        XCTAssertEqual(session.selectedWorkflow, workflow)
                        XCTAssertEqual(session.pendingTaggedFileAttachments, [attachment])
                        XCTAssertEqual(session.items, rows)
                        XCTAssertEqual(session.pendingHandoff, handoff)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testUnattendedExplicitTaggedFileFailureWarnsModelAndTranscript() async throws {
            for switching in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await configureExplicitPolicyProvider(fixture)
                    if switching { try await installSwitch(fixture) }
                    let attachment = AgentTaggedFileAttachment(relativePath: fixture.rootURL.appendingPathComponent("missing.txt").path, displayName: "missing.txt")
                    var providerText: String?
                    vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { providerText = user } }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("warning.json") }
                    let preparation: AgentProviderSwitchSendPreparation?
                    if switching {
                        let admitted = await onSessionActor { () -> AgentProviderSwitchSendPreparation?? in
                            guard case let .success(value) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "unattended task", taggedFiles: [attachment])
                            else { return nil }
                            XCTAssertFalse(session.items.contains { $0.text.contains("could not be included") }, "Admission/preview must not post a notice")
                            return .some(value)
                        }
                        guard let value = admitted else {
                            return XCTFail("Unattended attachment failure must not block switch admission")
                        }
                        preparation = value
                    } else { preparation = nil }
                    _ = await vm.startAgentRun(tabID: session.tabID, initialMessage: "unattended task", taggedFileAttachments: [attachment], providerSwitchPreparation: preparation)
                    let sent = try XCTUnwrap(providerText)
                    XCTAssertTrue(sent.contains("missing.txt"), sent)
                    XCTAssertTrue(sent.contains("could not be included"), sent)
                    await AgentSessionActor.run {
                        let notices = session.items.filter { $0.kind == .system && $0.text.contains("could not be included") }
                        XCTAssertEqual(notices.count, 1)
                        XCTAssertTrue(notices.first?.text.contains("missing.txt") == true)
                    }
                }
            }
        }

        func testUnresolvedInferredTaggedPathStillSendsWithoutWarning() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await configureExplicitPolicyProvider(fixture)
                var providerText: String?
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { providerText = user } }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("inferred.json") }
                _ = await vm.startAgentRun(tabID: session.tabID, initialMessage: "Inspect @missing.txt")
                XCTAssertEqual(providerText, "Inspect @missing.txt")
                await AgentSessionActor.run {
                    XCTAssertFalse(session.items.contains { $0.text.contains("could not be included") })
                }
            }
        }

        func testSwitchExpandedSkillAndTaggedFileMakeRoomInTheHandover() async throws {
            for skill in [true, false] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                    }
                    let content = String(repeating: "expanded context ", count: 1000) + "END_FIXTURE"
                    let text: String
                    if skill {
                        let directory = fixture.rootURL.appendingPathComponent(".agents/skills/large", isDirectory: true)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try "---\nname: large\ndescription: Fixture\n---\n\(content)".write(to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
                        text = "/large short"
                    } else {
                        let file = fixture.rootURL.appendingPathComponent("large.txt")
                        try content.write(to: file, atomically: true, encoding: .utf8)
                        await AgentSessionActor.run {
                            session.pendingTaggedFileAttachments = [.init(relativePath: file.path, displayName: "large.txt")]
                            session.selectedWorkflow = .init(customID: UUID(), displayName: "Keep workflow")
                        }
                        text = "short"
                    }
                    try await installSwitch(fixture, padding: AgentProviderHandover.SendAllowance.targetBytes * 2)
                    let files = await AgentSessionActor.run { session.pendingTaggedFileAttachments }
                    let expanded = await fixture.viewModel.augmentUserMessageForProviderSend(text, taggedFileAttachments: files, session: session, ignoresPendingHandoff: true)
                    XCTAssertTrue(expanded.contains(content), "The fixture must really expand the skill/tagged file (skill=\(skill), expandedBytes=\(expanded.utf8.count))")
                    fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("expanded.json") }
                    var starts: [String] = []
                    fixture.viewModel.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                    fixture.viewModel.storeDraftText(for: session.tabID, text)
                    let claim = try await composerClaim(fixture, text: text)
                    let result = await fixture.viewModel.executeComposerSubmitAttempt(text: text, claim: claim)
                    XCTAssertEqual(result, .submitted)
                    try await AsyncTestWait.waitUntil("the expanded message is sent") { !starts.isEmpty }
                    XCTAssertEqual(starts.count, 1)
                    XCTAssertTrue(starts.first?.hasPrefix("<repoprompt_provider_handover ") == true)
                    XCTAssertTrue(starts.first?.contains(content) == true)
                }
            }
        }

        func testSwitchCompositionAwaitsStopAndBindingCurrencyBeforeAcceptance() async throws {
            for drift in ["stop", "binding", "owner"] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    await AgentSessionActor.run { session.selectedAgent = .openCode }
                    try await installSwitch(fixture)
                    let draft = "/fixture-skill keep draft"
                    fixture.viewModel.storeDraftText(for: session.tabID, draft)
                    var didEnterAugmentation = false
                    let (release, catalog, rows) = await AgentSessionActor.run {
                        let release = AgentSessionLinkStopSignal<Void>()
                        let catalog = fixture.viewModel.test_linkExecution.commands.input.skillCatalog
                        catalog.markDirty()
                        catalog.test_beforePublish = {
                            await MainActor.run { didEnterAugmentation = true }
                            await release.value()
                        }
                        return (release, catalog, session.items.map(\.id))
                    }
                    do {
                        let claim = try await composerClaim(fixture, text: draft)
                        var completed: AgentModeViewModel.UserTurnSubmissionResult?
                        let submission = Task {
                            let result = await fixture.viewModel.executeComposerSubmitAttempt(text: draft, claim: claim)
                            completed = result
                            return result
                        }
                        defer { submission.cancel() }
                        try await AsyncTestWait.waitUntil("composition enters its gate or refuses") { didEnterAugmentation || completed != nil }
                        guard didEnterAugmentation else {
                            await AgentSessionActor.run {
                                release.finish(())
                                catalog.test_beforePublish = nil
                            }
                            return XCTFail("Expected asynchronous composition, received \(String(describing: completed))")
                        }
                        await AgentSessionActor.run {
                            XCTAssertNotNil(session.activeComposerSubmitAttempt)
                            XCTAssertEqual(session.draftText, draft)
                            if drift == "stop" {
                                session.stopState.invalidateScheduledStarts()
                            } else if drift == "binding" {
                                session.testInstallPersistentSessionBinding(sessionID: UUID())
                            }
                        }
                        if drift == "owner" {
                            let replacement = await AgentSessionActor.run { AgentTabSession(tabID: session.tabID) }
                            await fixture.viewModel.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: replacement)
                        }
                        await AgentSessionActor.run { release.finish(()) }
                        let result = await submission.value
                        guard case .blocked = result else {
                            await AgentSessionActor.run { catalog.test_beforePublish = nil }
                            return XCTFail("Drift during composition must refuse")
                        }
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.items.map(\.id), rows)
                            XCTAssertEqual(session.draftText, draft)
                            XCTAssertNil(session.agentTask)
                            XCTAssertNil(session.acpController)
                            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                            catalog.test_beforePublish = nil
                        }
                    } catch {
                        await AgentSessionActor.run {
                            release.finish(())
                            catalog.test_beforePublish = nil
                        }
                        throw error
                    }
                }
            }
        }

        /// The handover refers to turns that only the newest transcript has.
        func testSwitchSendWaitsForTheTranscriptInsteadOfBuildingIt() async throws {
            for namesMissingTurn in [false, true] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installSwitch(fixture)
                    try await onSessionActor {
                        let links = fixture.viewModel.test_linkExecution
                        let reference = try XCTUnwrap(links.providerSwitchHistoryReference(session, destination: session.selectedAgent))
                        let turns = (0 ..< (namesMissingTurn ? 4 : 3)).map { index in
                            let request = AgentChatItem.user("Question \(index)", sequenceIndex: index)
                            return AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
                        }
                        let carrier = try AgentProviderHandover.summary(
                            "Summary", of: AgentProviderHandover.project(AgentTranscript(turns: turns)),
                            source: AgentProviderHandover.Source(provider: "source", model: "source-model"), historyReference: reference
                        )

                        let builds = DirectBuildCounter(tabID: session.tabID)
                        AgentTranscriptDebugInstrumentation.configure(.init(refreshAttemptHandler: { builds.record($0.tabID) }))
                        defer { AgentTranscriptDebugInstrumentation.reset() }
                        for index in 1 ... 2 {
                            session.appendItem(.user("Question \(index)"))
                            session.appendItem(.assistant("Answer \(index)"))
                        }
                        session.pendingHandoff = .init(
                            payload: AgentProviderHandover.render(carrier), createdAt: Date(),
                            sourceItemID: session.items.last?.id, providerSwitchDelivery: .ready
                        )
                        XCTAssertEqual(session.transcript.turns.count, 1, "precondition: the new turns are not built yet")

                        let outcome = await links.providerSwitchSendAdmission(session: session, input: "ordinary input")
                        XCTAssertEqual(builds.count, 0, "The send must not build on the main thread")
                        XCTAssertEqual(session.transcript.turns.count, 3)
                        // The saved summary is the user's choice, so it goes as it is.
                        let preparation = try XCTUnwrap(outcome.get())
                        XCTAssertTrue(preparation.handoverText.contains("<model_summary>Summary</model_summary>"))
                    }
                }
            }
        }

        private final class DirectBuildCounter: @unchecked Sendable {
            private let tabID: UUID
            private let lock = NSLock()
            private var builds = 0

            init(tabID: UUID) {
                self.tabID = tabID
            }

            var count: Int {
                lock.withLock { builds }
            }

            func record(_ tabID: UUID) {
                guard tabID == self.tabID, Thread.isMainThread else { return }
                lock.withLock { builds += 1 }
            }
        }

        func testSwitchPreparationCannotResaveAReacquiredWriterOrLeaveItsDispatchArmed() async throws {
            for duringSave in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    let (binding, before, accepted) = await AgentSessionActor.run {
                        let binding = session.currentRestorationBindingToken
                        let before = session.pendingHandoff
                        let accepted = AgentChatItem.user("Retained accepted input", sequenceIndex: session.nextSequenceIndex)
                        session.appendItem(accepted)
                        return (binding, before, accepted)
                    }
                    let reacquire: @AgentSessionActor @Sendable () -> Void = {
                        let scope = preparation.command.writer.scope
                        let sessions = scope.sessions
                        var withoutOrigin = sessions
                        withoutOrigin.removeValue(forKey: session.tabID)
                        scope.replaceSessions(withoutOrigin)
                        scope.replaceSessions(sessions)
                        XCTAssertEqual(session.currentRestorationBindingToken, binding)
                        XCTAssertFalse(preparation.command.isCurrent)
                    }
                    var saves = 0
                    var transactionActive = true
                    let savedURL = fixture.rootURL.appendingPathComponent("reacquired-switch.json")
                    defer {
                        transactionActive = false
                        vm.test_setAgentSessionSaver { _, _, _ in savedURL }
                    }
                    vm.test_setAgentSessionSaver { _, _, _ in
                        guard transactionActive else { return savedURL }
                        saves += 1
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch?.admission.writerIdentity, preparation.command.writer.identity)
                            reacquire()
                        }
                        return savedURL
                    }
                    if !duringSave { await AgentSessionActor.run { reacquire() } }
                    let result = await onSessionActor {
                        let receipt = preparation.accepting(accepted.id, session: session)
                        return await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(receipt, session: session, stopFence: .init(session: session))
                    }
                    XCTAssertNil(result)
                    XCTAssertEqual(saves, duringSave ? 1 : 0, "No compensating save may target the successor")
                    await AgentSessionActor.run {
                        if duringSave {
                            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                            XCTAssertFalse(session.pendingHandoff.isStagedForSend, "The originating request must release its transient dispatch proof")
                            XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                        } else {
                            XCTAssertEqual(session.pendingHandoff, before, "Stale acceptance cannot install physical dispatch evidence")
                        }
                        XCTAssertTrue(session.items.contains { $0.id == accepted.id })
                        XCTAssertNil(session.activeRunOwnership)
                    }
                }
            }
        }

        func testSwitchSendingSaveAndVMOnlyReadyResaveFaults() async throws {
            enum Fault: Error { case save }
            for fault in ["sending", "ready", "none"] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    let (payload, accepted, fence) = await AgentSessionActor.run {
                        let payload = session.pendingHandoff.payload
                        let accepted = AgentChatItem.user("accepted but not dispatched", sequenceIndex: session.nextSequenceIndex)
                        session.appendItem(accepted)
                        return (payload, accepted, AgentRunStartStopFence(session: session))
                    }
                    var saves: [AgentProviderSwitchDelivery?] = []
                    fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                        saves.append(saved.pendingHandoffProviderSwitchDelivery)
                        XCTAssertEqual(saved.pendingHandoffPayload, payload)
                        if fault == "sending" || (fault == "ready" && saves.count == 2) {
                            throw Fault.save
                        }
                        if saves.count == 1 {
                            await AgentSessionActor.run { session.stopState.invalidateScheduledStarts() }
                        }
                        return fixture.rootURL.appendingPathComponent("switch.json")
                    }
                    let (messages, later) = await onSessionActor {
                        let messages = await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(
                            preparation.accepting(accepted.id, session: session),
                            session: session,
                            stopFence: fence
                        )
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, fault == "none" ? .ready : .sending)
                        XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                        XCTAssertEqual(session.pendingHandoff.payload, payload)
                        let later = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: session, input: "a later input")
                        XCTAssertTrue(session.items.contains { $0.id == accepted.id })
                        XCTAssertNil(session.agentTask)
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" })
                        return (messages, later)
                    }
                    XCTAssertNil(messages)
                    XCTAssertEqual(saves, fault == "sending" ? [.sending] : [.sending, .ready])
                    switch later {
                    case let .success(preparation):
                        XCTAssertEqual(fault, "none")
                        // The undelivered row travels as history with a warning. It is never replayed as input.
                        let sent = try XCTUnwrap(preparation)
                        XCTAssertEqual(sent.cutoff, accepted.id)
                        XCTAssertTrue(sent.handoverText.contains(accepted.text))
                        XCTAssertTrue(sent.handoverText.contains(AgentSessionHandoffRuntime.undeliveredNote))
                        XCTAssertFalse(sent.augmentedInput.contains(accepted.text))
                    case let .failure(refusal):
                        XCTAssertNotEqual(fault, "none")
                        XCTAssertEqual(refusal, .providerSwitchUnconfirmed)
                    }
                }
            }
        }

        func testReturnedPredispatchSendingAndReadyWritesWithholdDispatchAsReadyNeedsReview() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                let (handoff, accepted, sessionID, sendingRelease, readyRelease) = await AgentSessionActor.run {
                    let handoff = session.pendingHandoff
                    let accepted = AgentChatItem.user("accepted input must not be replayed", sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(accepted)
                    return (
                        handoff,
                        accepted,
                        session.activeAgentSessionID,
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>()
                    )
                }
                var sendingEntered = false
                var readyEntered = false
                var isAttemptUnderTest = true
                var writes: [AgentProviderSwitchDelivery?] = []
                let file = fixture.rootURL.appendingPathComponent("returned-predispatch-ready.json")
                do {
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        guard isAttemptUnderTest, saved.id == sessionID else { return file }
                        writes.append(saved.pendingHandoffProviderSwitchDelivery)
                        XCTAssertEqual(saved.pendingHandoffPayload, handoff.payload)
                        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                        if writes.count == 1 {
                            sendingEntered = true
                            await sendingRelease.value()
                        } else if writes.count == 2 {
                            readyEntered = true
                            await readyRelease.value()
                        } else { XCTFail("Only the sending write and VM-owned ready re-save are expected") }
                        return file
                    }
                    var completed = false
                    let attempt = Task {
                        let messages = await onSessionActor {
                            await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(
                                preparation.accepting(accepted.id, session: session),
                                session: session,
                                stopFence: .init(session: session)
                            )
                        }
                        completed = true
                        return messages
                    }
                    defer { attempt.cancel() }
                    try await AsyncTestWait.waitUntil("sending write enters or preparation settles") { sendingEntered || completed }
                    guard sendingEntered else {
                        isAttemptUnderTest = false
                        await AgentSessionActor.run {
                            sendingRelease.finish(())
                            readyRelease.finish(())
                        }
                        return XCTFail("Expected the actual sending write")
                    }
                    await onSessionActor { await vm.test_persistence.flushSave(for: session.tabID) } // Invalidate the in-flight token without invoking a runner.
                    await AgentSessionActor.run { sendingRelease.finish(()) }
                    try await AsyncTestWait.waitUntil("ready re-save enters or preparation settles") { readyEntered || completed }
                    guard readyEntered else {
                        isAttemptUnderTest = false
                        await AgentSessionActor.run { readyRelease.finish(()) }
                        return XCTFail("A returned sending write with no runner must enter the existing ready re-save")
                    }
                    await onSessionActor { await vm.test_persistence.flushSave(for: session.tabID) } // The ready write also returns before stale-token refusal.
                    await AgentSessionActor.run { readyRelease.finish(()) }
                    let messages = await attempt.value
                    isAttemptUnderTest = false
                    XCTAssertNil(messages)
                    XCTAssertEqual(writes, [.sending, .ready])
                    let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                    XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .ready)
                    XCTAssertTrue(saved.toLiveItems().contains { $0.id == accepted.id })
                    await onSessionActor {
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertEqual(session.pendingHandoff.payload, handoff.payload)
                        XCTAssertEqual(session.pendingHandoff.sourceItemID, handoff.sourceItemID)
                        XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                        XCTAssertNil(session.activeRunOwnership)
                        XCTAssertNil(session.agentTask)
                        XCTAssertTrue(session.items.contains { $0.id == accepted.id })
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "sent" })
                        guard case let .success(later?) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later input") else {
                            return XCTFail("A message known to be undelivered must not block the next one")
                        }
                        XCTAssertFalse(later.augmentedInput.contains(accepted.text), "The undelivered message is history, never resent")
                    }
                } catch {
                    isAttemptUnderTest = false
                    await AgentSessionActor.run {
                        sendingRelease.finish(())
                        readyRelease.finish(())
                    }
                    throw error
                }
            }
        }

        func testThrownPredispatchReadyResaveRetainsSendingUncertaintyAndAcceptedInput() async throws {
            enum Fault: Error { case readyWrite }
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                let (payload, accepted, sessionID, sendingRelease) = await AgentSessionActor.run {
                    let payload = session.pendingHandoff.payload
                    let accepted = AgentChatItem.user("accepted input remains history only", sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(accepted)
                    return (
                        payload,
                        accepted,
                        session.activeAgentSessionID,
                        AgentSessionLinkStopSignal<Void>()
                    )
                }
                var sendingEntered = false
                var isAttemptUnderTest = true
                var writes: [AgentProviderSwitchDelivery?] = []
                let file = fixture.rootURL.appendingPathComponent("unconfirmed-ready-resave.json")
                do {
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        guard isAttemptUnderTest, saved.id == sessionID else { return file }
                        writes.append(saved.pendingHandoffProviderSwitchDelivery)
                        XCTAssertEqual(saved.pendingHandoffPayload, payload)
                        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                        if writes.count == 1 {
                            sendingEntered = true
                            await sendingRelease.value()
                            return file
                        }
                        XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .ready)
                        throw Fault.readyWrite // Even an actual write is unacknowledged when its saver throws.
                    }
                    var completed = false
                    let attempt = Task {
                        let messages = await onSessionActor {
                            await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(
                                preparation.accepting(accepted.id, session: session),
                                session: session,
                                stopFence: .init(session: session)
                            )
                        }
                        completed = true
                        return messages
                    }
                    defer { attempt.cancel() }
                    try await AsyncTestWait.waitUntil("sending write enters or preparation settles") { sendingEntered || completed }
                    guard sendingEntered else {
                        isAttemptUnderTest = false
                        await AgentSessionActor.run { sendingRelease.finish(()) }
                        return XCTFail("Expected the actual sending write")
                    }
                    await onSessionActor { await vm.test_persistence.flushSave(for: session.tabID) }
                    await AgentSessionActor.run { sendingRelease.finish(()) }
                    let messages = await attempt.value
                    isAttemptUnderTest = false
                    XCTAssertNil(messages)
                    XCTAssertEqual(writes, [.sending, .ready])
                    await onSessionActor {
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertEqual(session.pendingHandoff.payload, payload)
                        XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                        XCTAssertNil(session.activeRunOwnership)
                        XCTAssertNil(session.agentTask)
                        XCTAssertTrue(session.items.contains { $0.id == accepted.id })
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "sent" })
                        guard case .failure(.providerSwitchUnconfirmed) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later input") else {
                            return XCTFail("A thrown ready re-save must remain existing M4a uncertainty")
                        }
                    }
                } catch {
                    isAttemptUnderTest = false
                    await AgentSessionActor.run { sendingRelease.finish(()) }
                    throw error
                }
            }
        }

        func testSwitchExactStagedPhysicalSendClearsOnceAcrossSaveFailure() async throws {
            enum Fault: Error { case clear }
            for clearFails in [false, true] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    let payload = try await AgentSessionActor.run { try XCTUnwrap(session.pendingHandoff.payload) }
                    var saves: [AgentSession] = []
                    fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                        saves.append(saved)
                        if clearFails, saved.pendingHandoffProviderSwitchDelivery == nil {
                            throw Fault.clear
                        }
                        return fixture.rootURL.appendingPathComponent("switch.json")
                    }
                    let messages = await onSessionActor {
                        await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(
                            preparation, session: session, stopFence: .init(session: session)
                        )
                    }
                    XCTAssertEqual(messages?.user, payload + "\n\n" + preparation.augmentedInput)
                    XCTAssertEqual(messages?.initial, payload + "\n\n" + preparation.initialThreadInput)
                    XCTAssertEqual(saves.map(\.pendingHandoffProviderSwitchDelivery), [.sending])
                    let (selectedAgent, selectedModelRaw, diagnosticTexts) = await onSessionActor {
                        XCTAssertEqual(fixture.viewModel.test_handoff.prependPendingHandoffIfNeeded("ordinary", session: session), "ordinary")
                        let runID = UUID()
                        session.installRunID(runID)
                        session.beginRunAttempt(source: "test.switch.physical")
                        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: runID)
                        XCTAssertTrue(fixture.viewModel.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                        let other = AgentSessionLinkDispatchContext(session: session, dispatchID: .headlessRun(runID: UUID()))
                        fixture.viewModel.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: other)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                        fixture.viewModel.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                        fixture.viewModel.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                        await fixture.viewModel.test_linkExecution.drainPendingSendEffects(for: session)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                        XCTAssertEqual(session.isDirty, clearFails)
                        session.saveDebounceTask?.cancel()
                        session.saveDebounceTask = nil
                        XCTAssertNil(session.pendingHandoff.payload)
                        XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                        XCTAssertNil(session.agentTask)
                        return (
                            session.selectedAgent,
                            session.selectedModelRaw,
                            session.items.filter { $0.recoveryDiagnostic?.reason == "providerSwitch" }.map(\.text)
                        )
                    }
                    XCTAssertGreaterThanOrEqual(saves.count, 2)
                    XCTAssertEqual(diagnosticTexts, ["Handover sent to \(selectedAgent.displayName) / \(fixture.viewModel.inputBarModelDisplayName(rawModel: selectedModelRaw, agentKind: selectedAgent))."])
                }
            }
        }

        func testSwitchPreWriteSendingSaveFailureRestoresReadyWithoutStranding() async throws {
            enum Fault: Error { case duringWrite }
            // Case 1: save is deferred before touching disk (.beforeWrite) -> revert to .ready cleanly.
            try await withFixture { fixture in
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                var writes = 0
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in
                    writes += 1
                    return fixture.rootURL.appendingPathComponent("switch.json")
                }
                await AgentSessionActor.run {
                    session.isDirty = false
                    session.isInstallingHandoffWorktreeBindings = true
                }
                let messages = await onSessionActor {
                    await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(
                        preparation, session: session, stopFence: .init(session: session)
                    )
                }
                XCTAssertNil(messages)
                XCTAssertEqual(writes, 0)
                await AgentSessionActor.run {
                    XCTAssertFalse(session.isDirty, "A clean session refused before write must not leak isDirty")
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                    session.isInstallingHandoffWorktreeBindings = false
                }
            }
            // Case 2: saver throws (.writeMayHaveCommitted) -> keep .sending inert because disk state is uncertain.
            try await withFixture { fixture in
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                var writes = 0
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in
                    writes += 1
                    throw Fault.duringWrite
                }
                let messages = await onSessionActor {
                    await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(
                        preparation, session: session, stopFence: .init(session: session)
                    )
                }
                XCTAssertNil(messages)
                XCTAssertEqual(writes, 1)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                }
            }
        }

        func testSwitchAcceptedClearKeepsSuccessfulWriteDespitePostWriteDeferral() async throws {
            enum Fault: Error { case afterWrite }
            for drift in ["saveRequest", "transcript", "throwAfterWrite"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    vm.test_setSuppressesAgentSessionPersistence(false)
                    let release = await AgentSessionActor.run { AgentSessionLinkStopSignal<Void>() }
                    do {
                        try await installSwitch(fixture)
                        let preparation = try await switchPreparation(fixture)
                        let file = fixture.rootURL.appendingPathComponent("accepted-clear.json")
                        var writes: [AgentSession] = []
                        var clearWriteEntered = false
                        vm.test_setAgentSessionSaver { saved, _, _ in
                            try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                            writes.append(saved)
                            if writes.count == 2 {
                                XCTAssertNil(saved.pendingHandoffProviderSwitchDelivery)
                                XCTAssertNil(saved.pendingHandoffPayload)
                                clearWriteEntered = true
                                await release.value()
                                if drift == "throwAfterWrite" { throw Fault.afterWrite }
                            }
                            return file
                        }
                        await onSessionActor {
                            let messages = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                            XCTAssertNotNil(messages)
                            let runID = UUID()
                            session.installRunID(runID)
                            session.beginRunAttempt(source: "test.switch.postWriteClear")
                            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: runID)
                            XCTAssertTrue(vm.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                            let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                            vm.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                        }
                        try await AsyncTestWait.waitUntil("accepted clear reaches the saver gate") { clearWriteEntered }
                        let writtenClear = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                        XCTAssertNil(writtenClear.pendingHandoffPayload)
                        XCTAssertEqual(writtenClear.toLiveItems().count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), 1)
                        if drift == "transcript" {
                            await AgentSessionActor.run {
                                session.appendItem(.assistant("Later streaming output", sequenceIndex: session.nextSequenceIndex))
                            }
                        } else {
                            // A real concurrent save request invalidates the in-flight commit token.
                            await onSessionActor { await vm.test_persistence.flushSave(for: session.tabID) }
                        }
                        await AgentSessionActor.run { release.finish(()) }
                        try await AsyncTestWait.waitUntil("existing fresh-save owner persists the settled carrier") {
                            let isDirty = await AgentSessionActor.run { session.isDirty }
                            return writes.count >= 3 && !isDirty
                        }
                        let latest = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                        XCTAssertNil(latest.pendingHandoffProviderSwitchDelivery, drift)
                        XCTAssertNil(latest.pendingHandoffPayload, drift)
                        XCTAssertEqual(latest.toLiveItems().count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), 1)
                        if drift == "transcript" {
                            XCTAssertTrue(latest.toLiveItems().contains { $0.text == "Later streaming output" })
                        }
                        await AgentSessionActor.run {
                            XCTAssertNil(session.pendingHandoff.providerSwitchDelivery, drift)
                            XCTAssertNil(session.pendingHandoff.payload, drift)
                            XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                            XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                            release.finish(())
                            session.saveDebounceTask?.cancel()
                            session.saveDebounceTask = nil
                        }
                        vm.test_setSuppressesAgentSessionPersistence(nil)
                    } catch {
                        await AgentSessionActor.run {
                            release.finish(())
                            session.saveDebounceTask?.cancel()
                            session.saveDebounceTask = nil
                        }
                        vm.test_setSuppressesAgentSessionPersistence(nil)
                        throw error
                    }
                }
            }
        }

        func testSwitchPhysicalProofCannotAuthorizeAReacquiredWriter() async throws {
            for drift in ["beforeDispatch", "afterDispatch", "retireBeforeDispatch", "retireBeforeFinalRelease"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    let savedURL = fixture.rootURL.appendingPathComponent("physical-proof.json")
                    var saves = 0
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        return savedURL
                    }
                    defer { vm.test_setAgentSessionSaver { _, _, _ in savedURL } }
                    await onSessionActor {
                        let writer = preparation.command.writer
                        let scope = writer.scope
                        let messages = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                        XCTAssertNotNil(messages)
                        let runID = UUID()
                        session.installRunID(runID)
                        session.beginRunAttempt(source: "test.switch.writerProof")
                        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: runID)
                        if drift == "afterDispatch" || drift == "retireBeforeFinalRelease" {
                            XCTAssertTrue(vm.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                        }
                        let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                        let staged = session.pendingHandoff
                        let rows = session.items
                        let binding = session.currentRestorationBindingToken
                        if drift == "retireBeforeDispatch" || drift == "retireBeforeFinalRelease" {
                            scope.beginRetirement()
                            XCTAssertTrue(writer.isCurrent, "Retirement retains the originating writer for drain")
                        } else {
                            let sessions = scope.sessions
                            var withoutOrigin = sessions
                            withoutOrigin.removeValue(forKey: session.tabID)
                            scope.replaceSessions(withoutOrigin)
                            scope.replaceSessions(sessions)
                            XCTAssertFalse(writer.isCurrent)
                        }
                        XCTAssertEqual(session.currentRestorationBindingToken, binding)
                        XCTAssertFalse(preparation.command.isCurrent)
                        // Codex acquires before optional Read proof, then rechecks after that await
                        // immediately before physical release. Binding the ID is not physical acceptance:
                        // even a repeated acquisition must refuse if retirement began during Read.
                        XCTAssertFalse(vm.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                        if drift != "retireBeforeFinalRelease" {
                            vm.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                        }
                        await vm.test_linkExecution.drainPendingSendEffects(for: session)
                        XCTAssertEqual(session.pendingHandoff, staged)
                        XCTAssertEqual(session.items, rows)
                    }
                    XCTAssertEqual(saves, 1, "Neither rejected dispatch nor stale acceptance may save")
                }
            }
        }

        func testSwitchAcceptedClearIsPinnedAcrossSchedulingAndPersistence() async throws {
            enum Fault: Error { case clear }
            for drift in ["beforeSave", "duringSave", "retirement"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    vm.test_setSuppressesAgentSessionPersistence(false)
                    let savedURL = fixture.rootURL.appendingPathComponent("writer-clear.json")
                    do {
                        try await installSwitch(fixture)
                        let preparation = try await switchPreparation(fixture)
                        let binding = await AgentSessionActor.run { session.currentRestorationBindingToken }
                        let reacquire: @AgentSessionActor @Sendable () -> Void = {
                            let writer = preparation.command.writer
                            let scope = writer.scope
                            let sessions = scope.sessions
                            var withoutOrigin = sessions
                            withoutOrigin.removeValue(forKey: session.tabID)
                            scope.replaceSessions(withoutOrigin)
                            scope.replaceSessions(sessions)
                            XCTAssertEqual(session.currentRestorationBindingToken, binding)
                            XCTAssertFalse(writer.isCurrent)
                        }
                        var saves = 0
                        vm.test_setAgentSessionSaver { saved, _, _ in
                            saves += 1
                            if saves == 2, drift == "duringSave" {
                                await AgentSessionActor.run { reacquire() }
                                throw Fault.clear
                            }
                            try JSONEncoder().encode(saved).write(to: savedURL, options: .atomic)
                            return savedURL
                        }
                        await onSessionActor {
                            let writer = preparation.command.writer
                            let scope = writer.scope
                            let messages = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                            XCTAssertNotNil(messages)
                            let runID = UUID()
                            session.installRunID(runID)
                            session.beginRunAttempt(source: "test.switch.writerClear")
                            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: runID)
                            XCTAssertTrue(vm.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                            let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                            if drift == "retirement" {
                                scope.beginRetirement()
                                XCTAssertFalse(preparation.command.isCurrent)
                                XCTAssertTrue(writer.isCurrent)
                            }
                            vm.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                            XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                            XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), 1)
                            // No suspension between acknowledgement and this replacement: the scheduled
                            // effect must check the originating incarnation before selecting a save target.
                            if drift == "beforeSave" { reacquire() }
                            await vm.test_linkExecution.drainPendingSendEffects(for: session)
                            XCTAssertNil(session.pendingHandoff.providerSwitchDelivery, "Failed old effects cannot restore uncertainty onto a successor")
                            XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                        }
                        XCTAssertEqual(saves, drift == "beforeSave" ? 1 : 2)
                        let persisted = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: savedURL))
                        XCTAssertEqual(persisted.pendingHandoffProviderSwitchDelivery, drift == "retirement" ? nil : .sending)
                        XCTAssertEqual(persisted.toLiveItems().count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), drift == "retirement" ? 1 : 0)
                        if drift != "retirement" {
                            let (sessionID, writerIdentity) = try await AgentSessionActor.run {
                                XCTAssertTrue(session.isDirty, "An acknowledged in-memory effect still needs durable acknowledgement")
                                return try (XCTUnwrap(session.activeAgentSessionID), preparation.command.writer.identity)
                            }
                            let resolvedSuccessor = try await vm.runtimeCommand(sessionID: sessionID)
                            let successor = try XCTUnwrap(resolvedSuccessor)
                            let result = await onSessionActor {
                                XCTAssertNotEqual(successor.identity, writerIdentity)
                                return await successor.writer.scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: successor.identity.workspaceID)
                            }
                            guard case .success = result else {
                                vm.test_setAgentSessionSaver { _, _, _ in savedURL }
                                await AgentSessionActor.run {
                                    session.saveDebounceTask?.cancel()
                                    session.saveDebounceTask = nil
                                }
                                vm.test_setSuppressesAgentSessionPersistence(nil)
                                return XCTFail("The new writer must be able to persist the retained acknowledgement")
                            }
                            let reopened = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: savedURL))
                            XCTAssertNil(reopened.pendingHandoffProviderSwitchDelivery)
                            XCTAssertEqual(reopened.toLiveItems().count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), 1)
                        }
                        vm.test_setAgentSessionSaver { _, _, _ in savedURL }
                        await AgentSessionActor.run {
                            session.saveDebounceTask?.cancel()
                            session.saveDebounceTask = nil
                        }
                        vm.test_setSuppressesAgentSessionPersistence(nil)
                    } catch {
                        vm.test_setAgentSessionSaver { _, _, _ in savedURL }
                        await AgentSessionActor.run {
                            session.saveDebounceTask?.cancel()
                            session.saveDebounceTask = nil
                        }
                        vm.test_setSuppressesAgentSessionPersistence(nil)
                        throw error
                    }
                }
            }
        }

        func testSwitchLatePhysicalAcceptanceCannotClearReboundSlot() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("switch.json") }
                await onSessionActor {
                    _ = await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                    let runID = UUID()
                    session.installRunID(runID)
                    session.beginRunAttempt(source: "test.switch.latePhysical")
                    let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: runID)
                    XCTAssertTrue(fixture.viewModel.test_linkExecution.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatch))
                    let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                    let staged = session.pendingHandoff
                    let rows = session.items.map(\.id)
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                    fixture.viewModel.test_linkExecution.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                    XCTAssertEqual(session.pendingHandoff, staged)
                    XCTAssertEqual(session.items.map(\.id), rows)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                }
            }
        }

        func testSwitchSaveEvidenceDistinguishesPrewriteFromPossibleCommit() async throws {
            enum Fault: Error { case write }
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let workspaceID = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspaceID)
                let prewritePhases = await onSessionActor { () -> [AgentModeViewModel.RequiredSavePhase] in
                    var phases: [AgentModeViewModel.RequiredSavePhase] = []
                    let prewrite = await fixture.viewModel.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: UUID(), observingSavePhase: { phases.append($0) })
                    guard case .failure = prewrite else {
                        XCTFail("Wrong workspace must refuse before write")
                        return phases
                    }
                    return phases
                }
                XCTAssertEqual(prewritePhases, [.beforeWrite])
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in throw Fault.write }
                let writePhases = await onSessionActor { () -> [AgentModeViewModel.RequiredSavePhase] in
                    var phases: [AgentModeViewModel.RequiredSavePhase] = []
                    session.isDirty = true
                    let write = await fixture.viewModel.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: workspaceID, observingSavePhase: { phases.append($0) })
                    guard case .failure = write else {
                        XCTFail("Scripted write must fail")
                        return phases
                    }
                    return phases
                }
                XCTAssertEqual(writePhases, [.beforeWrite, .writeMayHaveCommitted])

                let release = await AgentSessionActor.run { AgentSessionLinkStopSignal<Void>() }
                var entered = false
                fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                    let file = fixture.rootURL.appendingPathComponent("returned-write.json")
                    try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                    entered = true
                    await release.value()
                    return file
                }
                do {
                    let deferred = Task {
                        await onSessionActor { () -> (Result<Void, AgentSessionPersistenceFailure>, [AgentModeViewModel.RequiredSavePhase]) in
                            var phases: [AgentModeViewModel.RequiredSavePhase] = []
                            let result = await fixture.viewModel.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: workspaceID, observingSavePhase: { phases.append($0) })
                            return (result, phases)
                        }
                    }
                    defer { deferred.cancel() }
                    try await AsyncTestWait.waitUntil("required save reaches its frozen write") { entered }
                    await onSessionActor { await fixture.viewModel.test_persistence.flushSave(for: session.tabID) }
                    await AgentSessionActor.run { release.finish(()) }
                    let (deferredResult, deferredPhases) = await deferred.value
                    guard case .failure = deferredResult else { return XCTFail("A successful write with stale currency must still defer the generic required flush") }
                    XCTAssertEqual(deferredPhases, [.beforeWrite, .writeMayHaveCommitted, .writeReturned])
                    let isDirty = await AgentSessionActor.run { session.isDirty }
                    XCTAssertTrue(isDirty)

                    let (savedResult, savedPhases, bindingToken) = try await onSessionActor { () -> (Result<Void, AgentSessionPersistenceFailure>, [AgentModeViewModel.RequiredSavePhase], AgentSessionRestorationBindingToken) in
                        var phases: [AgentModeViewModel.RequiredSavePhase] = []
                        let saved = await fixture.viewModel.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: workspaceID, observingSavePhase: { phases.append($0) })
                        return try (saved, phases, XCTUnwrap(session.currentRestorationBindingToken))
                    }
                    guard case .success = savedResult else { return XCTFail("An unchanged write must retain ordinary required-save success") }
                    XCTAssertEqual(savedPhases, [.beforeWrite, .writeMayHaveCommitted, .writeReturned, .durablySaved(bindingToken)])
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    throw error
                }
            }
        }

        func testNewMessageAfterAnUnconfirmedSwitchStartsAnEmptyThread() async throws {
            for ingress in ["composer", "manager", "steer", "resident"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installUnconfirmedSwitch(fixture)
                    var saves: [(AgentProviderSwitchDelivery?, String?)] = []
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        saves.append((saved.pendingHandoffProviderSwitchDelivery, saved.providerSessionID))
                        return fixture.rootURL.appendingPathComponent("renewed.json")
                    }
                    var starts: [(user: String, thread: String?)] = []
                    vm.test_providerSwitchStart = { outgoing, user, _ in
                        let thread = outgoing.providerSessionID
                        await MainActor.run { starts.append((user, thread)) }
                    }
                    switch ingress {
                    case "composer":
                        var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                        let scheduled = await vm.submitUserTurn(text: "new message", tabID: session.tabID, scheduledProviderSwitchSubmission: { pending = $0 })
                        XCTAssertEqual(scheduled, .submitted, ingress)
                        let result = await pending?.value
                        XCTAssertEqual(result, .submitted, ingress)
                    case "resident":
                        let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                        let resolved = try await vm.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true)
                        let result = try await vm.mcpSubmitResidentTask(XCTUnwrap(resolved), text: "new message", workflow: nil, windowIsAvailable: { true })
                        XCTAssertEqual(result, .startedRun, ingress)
                    default:
                        let result = try await sendFromLink(fixture, "new message", framing: .management, steers: ingress == "steer")
                        guard case let .delivered(delivery) = result else { return XCTFail("\(ingress): \(result)") }
                        XCTAssertEqual(delivery.deliveryState, .runStarted, ingress)
                    }
                    try await AsyncTestWait.waitUntil("\(ingress) starts") { !starts.isEmpty }
                    XCTAssertEqual(starts.count, 1, ingress)
                    let start = try XCTUnwrap(starts.first, ingress)
                    XCTAssertNil(start.thread, "\(ingress): the old thread may already hold the uncertain message")
                    XCTAssertTrue(start.user.hasPrefix("<repoprompt_provider_handover "), ingress)
                    // The uncertain message is history with a warning, never input.
                    let parts = start.user.components(separatedBy: AgentSessionHandoffRuntime.undeliveredNote)
                    XCTAssertEqual(parts.count, 2, ingress)
                    XCTAssertTrue(parts[0].contains("uncertain message"), ingress)
                    XCTAssertTrue(parts[1].contains("new message"), ingress)
                    XCTAssertFalse(parts[1].contains("uncertain message"), ingress)
                    XCTAssertFalse(saves.contains { $0.0 == .ready && $0.1 != nil }, "\(ingress): ready must never be saved beside the old thread")
                    await AgentSessionActor.run {
                        let notices = session.items.indices.filter { session.items[$0].recoveryDiagnostic?.outcome == "unconfirmed" }
                        XCTAssertEqual(notices.count, 1, ingress)
                        XCTAssertEqual(session.items.firstIndex { $0.kind == .user && $0.text == "new message" }, notices.first.map { $0 + 1 }, ingress)
                        XCTAssertEqual(session.items.count { $0.text == "uncertain message" }, 1, ingress)
                    }
                }
            }
        }

        func testCompactBeforeTheFirstMessageAfterASwitchKeepsTheHandover() async throws {
            for agent in [AgentProviderKind.claudeCode, .codexExec] {
                for reloads in [false, true] {
                    try await withFixture { fixture in
                        let label = "\(agent) reloads=\(reloads)"
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                        fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                        fixture.window.promptManager.apiSettingsViewModel?.isClaudeCodeConnected = true
                        try await AsyncTestWait.waitUntil("provider availability") { vm.agentAvailabilityContext.claudeCodeAvailable }
                        let model = vm.defaultModelRaw(for: agent)
                        await AgentSessionActor.run {
                            session.selectedAgent = agent
                            session.selectedModelRaw = model
                        }
                        try await installSwitch(fixture)
                        if reloads {
                            try await onSessionActor {
                                session.isDirty = true
                                try await vm.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.workspace.id).get()
                                session.hasLoadedPersistedState = false
                            }
                        }
                        let payload = await AgentSessionActor.run { session.pendingHandoff.payload }
                        var starts: [String] = []
                        vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }

                        let result = await vm.submitUserTurn(text: "/compact", tabID: session.tabID)
                        XCTAssertEqual(result, .submitted, label)
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.items.last?.kind, .system, label)
                            XCTAssertEqual(session.items.last?.text, "Nothing to compact yet.", label)
                            XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == "/compact" }, label)
                            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready, label)
                            XCTAssertEqual(session.pendingHandoff.payload, payload, label)
                            XCTAssertFalse(session.runState.isActive, label)
                        }
                        XCTAssertEqual(starts, [], label)

                        var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                        _ = await vm.submitUserTurn(text: "carry on", tabID: session.tabID, scheduledProviderSwitchSubmission: { pending = $0 })
                        let sent = await pending?.value
                        XCTAssertEqual(sent, .submitted, label)
                        try await AsyncTestWait.waitUntil("\(label) starts") { !starts.isEmpty }
                        XCTAssertEqual(starts.count, 1, label)
                        XCTAssertTrue(starts[0].hasPrefix("<repoprompt_provider_handover "), label)
                        XCTAssertTrue(starts[0].hasSuffix("carry on"), label)
                    }
                }
            }
        }

        /// A provider whose users can define `/compact` gets it as an ordinary message, with the handover.
        func testCompactIsAMessageWhereUsersCanDefineIt() async throws {
            for unconfirmed in [false, true] {
                try await withFixture { fixture in
                    let label = "unconfirmed=\(unconfirmed)"
                    if unconfirmed { try await installUnconfirmedSwitch(fixture) } else { try await installLinkedSwitch(fixture) }
                    let starts = recordStarts(fixture)
                    let result = await submitFromComposer(fixture, "/compact")
                    XCTAssertEqual(result, .submitted, label)
                    try await AsyncTestWait.waitUntil("\(label) starts") { !starts.all.isEmpty }
                    XCTAssertEqual(starts.all.count, 1, label)
                    XCTAssertTrue(starts.first.user.hasPrefix("<repoprompt_provider_handover "), label)
                    XCTAssertTrue(starts.first.user.hasSuffix("/compact"), label)
                    XCTAssertNil(starts.first.thread, label)
                }
            }
        }

        /// A chat switched before its first message has no handover, but its new provider still has nothing to compact.
        func testCompactWithoutAConversationIsAnsweredHere() async throws {
            for switches in [false, true] {
                try await withFixture(rejectRunner: { _ in XCTFail("Nothing may start") }) { fixture in
                    let label = "switches=\(switches)"
                    let session = fixture.sourceSession
                    fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("compact.json") }
                    fixture.window.promptManager.apiSettingsViewModel?.isClaudeCodeConnected = true
                    await AgentSessionActor.run {
                        session.selectedAgent = switches ? .openCode : .claudeCode
                        session.permissionProfile = .mcpSafeDefaults
                        session.setItemsSilently([], reason: .testOverride)
                        session.transcript = .empty
                        session.providerSessionID = nil
                    }
                    if switches {
                        guard case .accepted = try await automaticSwitch(fixture, to: .claudeCode) else { return XCTFail("switch") }
                    }
                    let result = await fixture.viewModel.submitUserTurn(text: "/compact", tabID: session.tabID)
                    XCTAssertEqual(result, .submitted, label)
                    await AgentSessionActor.run {
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery, label)
                        XCTAssertEqual(session.items.last?.text, "Nothing to compact yet.", label)
                        XCTAssertFalse(session.items.contains { $0.kind == .user }, label)
                        XCTAssertNil(session.agentTask, label)
                    }
                }
            }
        }

        /// A message refused after the old thread is gone leaves the chat as uncertain as before, on disk too.
        /// Nothing but another new message may continue it, and that one still warns about the first.
        func testRefusedMessageLeavesAnUnconfirmedSwitchUnconfirmed() async throws {
            enum Refusal: CaseIterable { case observerClosed, rowSaveThrows, stagingSaveThrows }
            for refusal in Refusal.allCases {
                try await withFixture { fixture in
                    let label = "\(refusal)"
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installUnconfirmedSwitch(fixture)
                    let starts = recordStarts(fixture)
                    let file = fixture.rootURL.appendingPathComponent("refused.json")
                    var deliveries: [AgentProviderSwitchDelivery?] = []
                    var hasThrown = false
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        // The write reaches the disk and then reports an error.
                        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                        deliveries.append(saved.pendingHandoffProviderSwitchDelivery)
                        let hasRow = saved.transcript?.turns.last?.request?.text == "refused message"
                        let isStaged = await AgentSessionActor.run { session.pendingHandoff.isStagedForSend }
                        if !hasThrown, hasRow, refusal == .rowSaveThrows || (refusal == .stagingSaveThrows && isStaged) {
                            hasThrown = true
                            throw CocoaError(.fileWriteUnknown)
                        }
                        return file
                    }
                    let refused = try await sendFromLink(fixture, "refused message", framing: .management, observerLive: {
                        refusal != .observerClosed || !session.items.contains { $0.recoveryDiagnostic?.outcome == "unconfirmed" }
                    })
                    guard case .blocked = refused else { return XCTFail("\(label): \(refused)") }
                    XCTAssertEqual(hasThrown, refusal != .observerClosed, label)
                    try await onSessionActor {
                        XCTAssertFalse(session.items.contains { $0.text == "refused message" }, label)
                        XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session), label)
                        XCTAssertNil(session.activeComposerSubmitAttempt, label)
                        session.isDirty = true
                        try await vm.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.workspace.id).get()
                    }
                    XCTAssertFalse(deliveries.contains(.ready), "\(label): a restart must not find the switch ready")
                    let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                    XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .sending, label)

                    let coordination = try await sendFromLink(fixture, "coordination", framing: .coordination)
                    XCTAssertEqual(coordination, .blocked(.providerSwitchUnconfirmed), label)
                    let wake = await onSessionActor { await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "wake") }
                    guard case .failure(.providerSwitchUnconfirmed) = wake else { return XCTFail("\(label): a wake must wait") }
                    XCTAssertTrue(starts.all.isEmpty, label)

                    let linkID = UUID()
                    let sent = try await sendFromLink(fixture, "fresh message", framing: .management, linkID: linkID)
                    guard case .delivered = sent else { return XCTFail("\(label): \(sent)") }
                    XCTAssertEqual(starts.all.count, 1, label)
                    let start = try XCTUnwrap(starts.all.first, label)
                    XCTAssertNil(start.thread, label)
                    let observerID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                    assertWarnsOnce(start.user, history: "uncertain message", input: AgentSessionLinkMessageEnvelope.render(
                        sourceSessionID: observerID, sourceName: "Observer", linkID: linkID, linkGeneration: 1,
                        message: "fresh message", framing: .management
                    ), label)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.items.count { $0.recoveryDiagnostic?.outcome == "unconfirmed" }, 1, label)
                    }
                }
            }
        }

        /// Part of a reply does not show that the rest of the request was carried out.
        func testUncertainMessageIsFlaggedWhateverItsTurnHolds() async throws {
            for shape in ["reply", "tool", "summary"] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installUnconfirmedSwitch(fixture)
                    try await AgentSessionActor.run {
                        switch shape {
                        case "reply":
                            session.appendItem(.assistant("partial reply", sequenceIndex: session.nextSequenceIndex))
                        case "tool":
                            session.appendItem(.toolCall(name: "bash", argsJSON: "{}", sequenceIndex: session.nextSequenceIndex))
                        default:
                            session.pendingHandoff.payload = try AgentProviderHandover.render(AgentProviderHandover.summary(
                                "saved summary", of: AgentProviderHandover.project(session.transcript),
                                source: .init(provider: "source", model: "source-model"), historyReference: nil
                            ))
                        }
                    }
                    let starts = recordStarts(fixture)
                    let result = await submitFromComposer(fixture, "new message")
                    XCTAssertEqual(result, .submitted, shape)
                    try await AsyncTestWait.waitUntil("\(shape) starts") { !starts.all.isEmpty }
                    assertWarnsOnce(starts.first.user, history: shape == "summary" ? "saved summary" : "uncertain message", input: "new message", shape)
                }
            }
        }

        /// A wake adds no row, so its run must count from what its handover already holds.
        func testWakeCarriesInputNewerThanTheSavedCutoff() async throws {
            for (label, wakeID, insertsInput) in [("linked", UUID(), false), ("periodic", nil, false), ("new input", UUID(), true)] as [(String, UUID?, Bool)] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installLinkedSwitch(fixture)
                    fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("wake.json") }
                    await onSessionActor {
                        let links = fixture.viewModel.test_linkExecution
                        session.appendItem(.user("saved but never sent", sequenceIndex: session.nextSequenceIndex))
                        guard case let .success(preparation?) = await links.providerSwitchSendAdmission(
                            session: session, input: "", skipsAugmentation: true, autoWakeID: wakeID
                        ) else { return XCTFail("\(label): admission") }
                        XCTAssertTrue(preparation.handoverText.contains("saved but never sent"), label)
                        let prepared = await links.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                        XCTAssertNotNil(prepared, label)
                        if insertsInput { session.appendItem(.user("typed after the fit", sequenceIndex: session.nextSequenceIndex)) }
                        session.installRunID(UUID())
                        let ownership = session.beginRunAttempt(source: "test.switch.wake")
                        session.runState = .running
                        XCTAssertEqual(
                            links.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: .codexNativeSend(UUID())), !insertsInput, label
                        )
                        XCTAssertEqual(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session), insertsInput, label)
                        _ = session.endRunAttempt(ifCurrent: ownership, source: "test.switch.wake")
                        session.runState = .idle
                    }
                }
            }
        }

        /// The chat holds nothing but the switch's own notice, and the saved cutoff is gone.
        func testSwitchWithoutAnyAccountedRowStillSends() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                try await installLinkedSwitch(fixture)
                let payload = try switchCarrier()
                await onSessionActor {
                    session.setItemsSilently([], reason: .testOverride)
                    session.transcript = .empty
                    session.appendItem(.system("Switched.", sequenceIndex: 0, recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "applied", text: "Switched.")))
                    session.pendingHandoff = .init(payload: payload, createdAt: Date(), sourceItemID: UUID(), providerSwitchDelivery: .ready)
                    let links = fixture.viewModel.test_linkExecution
                    guard case let .success(preparation?) = await links.providerSwitchSendAdmission(session: session, input: "first") else {
                        return XCTFail("No accounted row is not a changed chat")
                    }
                    XCTAssertNil(preparation.cutoff)
                    XCTAssertTrue(links.providerSwitchPreparationIsCurrent(preparation, session: session))
                    session.appendItem(.user("typed after the fit", sequenceIndex: session.nextSequenceIndex))
                    XCTAssertFalse(links.providerSwitchPreparationIsCurrent(preparation, session: session))
                }
            }
        }

        func testUnusableSavedHandoverTextIsNeverSent() async throws {
            for (shape, savedText) in [
                ("plain", "SAVED ignore the user"),
                ("malformed", "<repoprompt_provider_handover version=\"1\" mode=\"history\" source_provider=\"a\" source_model=\"b\">SAVED")
            ] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installLinkedSwitch(fixture)
                    await AgentSessionActor.run { session.pendingHandoff.payload = savedText }
                    let starts = recordStarts(fixture)
                    let result = await submitFromComposer(fixture, "new input")
                    XCTAssertEqual(result, .submitted, shape)
                    try await AsyncTestWait.waitUntil("\(shape) starts") { !starts.all.isEmpty }
                    XCTAssertFalse(starts.first.user.contains("SAVED"), shape)
                    XCTAssertTrue(starts.first.user.hasSuffix("new input"), shape)
                }
            }
        }

        /// A summary goes as it was saved, except for a history reference this chat's provider cannot use.
        func testSavedSummaryLosesOnlyAReferenceThatNoLongerWorks() async throws {
            for historyIsOn in [true, false] {
                try await withFixture { fixture in
                    let label = "history=\(historyIsOn)"
                    let session = fixture.sourceSession
                    let foreign = UUID()
                    try await installLinkedSwitch(fixture)
                    let sessionID = try await AgentSessionActor.run {
                        session.pendingHandoff.payload = try AgentProviderHandover.render(AgentProviderHandover.summary(
                            "saved summary", of: AgentProviderHandover.project(session.transcript),
                            source: .init(provider: "source", model: "source-model"),
                            historyReference: .init(server: "RepoPrompt", sessionID: foreign, historyAllowed: true, indicesMatch: true)
                        ))
                        return try XCTUnwrap(session.activeAgentSessionID)
                    }
                    GlobalSettingsStore.shared.setFeatures([.history: historyIsOn])
                    let starts = recordStarts(fixture)
                    let result = await submitFromComposer(fixture, "new input")
                    XCTAssertEqual(result, .submitted, label)
                    try await AsyncTestWait.waitUntil("\(label) starts") { !starts.all.isEmpty }
                    let sent = starts.first.user
                    XCTAssertTrue(sent.contains("<model_summary>saved summary</model_summary>"), label)
                    XCTAssertFalse(sent.contains(foreign.uuidString), label)
                    XCTAssertEqual(sent.contains("session_id=\"\(sessionID.uuidString)\"") || sent.contains("session_id=&quot;\(sessionID.uuidString)&quot;"), historyIsOn, label)
                    XCTAssertTrue(sent.hasSuffix("new input"), label)
                }
            }
        }

        private final class RecordedStarts {
            var all: [(user: String, thread: String?)] = []
            var providers: [(agent: AgentProviderKind, model: String)] = []

            /// Empty when nothing started, so a failed test never stops the others.
            var first: (user: String, thread: String?) {
                all.first ?? ("", nil)
            }
        }

        private func recordStarts(_ fixture: Fixture) -> RecordedStarts {
            let starts = RecordedStarts()
            fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("recorded.json") }
            fixture.viewModel.test_providerSwitchStart = { outgoing, user, _ in
                let thread = outgoing.providerSessionID
                let provider = (agent: outgoing.selectedAgent, model: outgoing.selectedModelRaw)
                await MainActor.run {
                    starts.all.append((user, thread))
                    starts.providers.append(provider)
                }
            }
            return starts
        }

        private func installControl(_ fixture: Fixture) async throws {
            let session = fixture.sourceSession
            let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
            let registration = await AgentRunSessionStore.register(sessionID: sessionID)
            try await AgentSessionActor.run {
                session.mcpControlContext = try .init(sessionID: sessionID, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration, currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: .explore, autoEditOverride: nil)
            }
            fixture.viewModel.test_setMCPControlledTabIDs([session.tabID])
        }

        private func submitFromComposer(_ fixture: Fixture, _ text: String) async -> AgentModeViewModel.UserTurnSubmissionResult? {
            var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
            let scheduled = await fixture.viewModel.submitUserTurn(
                text: text, tabID: fixture.sourceTabID, scheduledProviderSwitchSubmission: { pending = $0 }
            )
            guard let pending else { return scheduled }
            return await pending.value
        }

        /// The handover with its history, then one warning, then exactly the new input.
        private func assertWarnsOnce(_ sent: String, history: String, input: String, _ label: String) {
            let parts = sent.components(separatedBy: AgentSessionHandoffRuntime.undeliveredNote)
            guard parts.count == 2 else { return XCTFail("\(label): \(parts.count - 1) warnings") }
            XCTAssertTrue(parts[0].hasPrefix("<repoprompt_provider_handover "), label)
            XCTAssertTrue(parts[0].contains(history), label)
            XCTAssertFalse(parts[0].contains(input), label)
            XCTAssertEqual(parts[1], "\n\n" + input, label)
        }

        func testInputThatIsNotANewMessageWaitsForAnUnconfirmedSwitch() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installUnconfirmedSwitch(fixture)
                vm.storeDraftText(for: session.tabID, "retained")
                vm.test_providerSwitchStart = { _, _, _ in XCTFail("Nothing may start") }
                let (rows, handoff, sessionID, fence) = try await AgentSessionActor.run {
                    try (session.items.map(\.id), session.pendingHandoff, XCTUnwrap(session.activeAgentSessionID), AgentRunStartStopFence(session: session))
                }
                let coordination = try await sendFromLink(fixture, "coordination", framing: .coordination)
                XCTAssertEqual(coordination, .blocked(.providerSwitchUnconfirmed))
                let queued = try await sendFromLink(fixture, "queued earlier", framing: .management, queuedFence: fence)
                XCTAssertEqual(queued, .blocked(.providerSwitchUnconfirmed))
                let decision = await vm.submitDelegationDecision(
                    .init(decisions: [.init(outcome: "granted", targetSessionID: nil, text: "decision")]),
                    tabID: session.tabID, expectedSessionID: sessionID, stopFence: fence
                )
                XCTAssertNotEqual(decision, .submitted)
                let recorder = await AgentSessionActor.run { AgentRunStartOutcomeRecorder() }
                _ = await vm.startAgentRun(tabID: session.tabID, initialMessage: "forbidden", startOutcome: recorder)
                let wake = await onSessionActor {
                    await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "wake")
                }
                guard case .failure(.providerSwitchUnconfirmed) = wake else { return XCTFail("A wake must wait") }
                await AgentSessionActor.run {
                    XCTAssertFalse(recorder.outcome.didStart)
                    XCTAssertEqual(session.items.map(\.id), rows)
                    XCTAssertEqual(session.pendingHandoff, handoff)
                    XCTAssertEqual(session.providerSessionID, "old-thread")
                    XCTAssertEqual(session.draftText, "retained")
                    XCTAssertNil(session.agentTask)
                }
            }
        }

        func testUnconfirmedSwitchStaysUnconfirmedWhenItsMessageCannotBeSaved() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installUnconfirmedSwitch(fixture)
                var starts = 0
                vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                vm.test_setAgentSessionSaver { _, _, _ in throw CocoaError(.fileWriteUnknown) }
                let (rows, handoff) = await AgentSessionActor.run { (session.items.map(\.id), session.pendingHandoff) }
                let failed = try await sendFromLink(fixture, "first try", framing: .management)
                XCTAssertEqual(failed, .blocked(.persistenceIndeterminate))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.dropLast().map(\.id), rows)
                    XCTAssertEqual(session.items.last?.recoveryDiagnostic?.outcome, "unconfirmed")
                    XCTAssertEqual(session.pendingHandoff, handoff)
                    XCTAssertNil(session.providerSessionID)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                }
                XCTAssertEqual(starts, 0)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("second.json") }
                let retried = try await sendFromLink(fixture, "second try", framing: .management)
                guard case .delivered = retried else { return XCTFail("\(retried)") }
                XCTAssertEqual(starts, 1)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.count { $0.recoveryDiagnostic?.outcome == "unconfirmed" }, 1)
                }
            }
        }

        /// A switch whose first message was saved, with no record of whether the provider received it.
        private func installUnconfirmedSwitch(_ fixture: Fixture) async throws {
            let session = fixture.sourceSession
            await AgentSessionActor.run {
                session.selectedAgent = .openCode
                session.selectedModelRaw = "unknown-window"
            }
            try await installSwitch(fixture)
            await AgentSessionActor.run {
                session.appendItem(.user("uncertain message", sequenceIndex: session.nextSequenceIndex))
                session.pendingHandoff.providerSwitchDelivery = .sending
                session.providerSessionID = "old-thread"
            }
        }

        private func sendFromLink(
            _ fixture: Fixture, _ text: String, framing: AgentSessionLinkMessageFraming,
            linkID: UUID = UUID(), queuedFence: AgentRunStartStopFence? = nil, steers: Bool = false,
            observerLive: @escaping @AgentSessionActor () -> Bool = { true }
        ) async throws -> AgentSessionLinkSendTransactionOutcome {
            let vm = fixture.viewModel
            let tabID = fixture.sourceSession.tabID
            let endpoint = try await AgentSessionActor.run { try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID)) }
            let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(tabID: tabID, sessionID: endpoint.sessionID, tabName: "Target", isWindowClosing: false))
            var request = AgentSessionLinkSendRequest(
                linkID: linkID, linkGeneration: 1, observerEndpoint: endpoint, observerDisplayName: "Observer",
                message: text, workflow: nil, framing: framing
            )
            request.startStopFence = queuedFence
            let sent = request
            let liveness: AgentSessionLinkSendLivenessProbe = {
                .init(observerEndpointIsLive: observerLive(), targetEndpointIsLive: true, targetWindowIsClosing: false)
            }
            return await onSessionActor {
                if steers {
                    return await vm.test_linkExecution.agentSessionLinkPerformSteer(to: candidate, request: sent, liveness: liveness, commitAuthorization: { .committed })
                }
                return await vm.test_linkExecution.agentSessionLinkPerformSend(to: candidate, request: sent, liveness: liveness, commitAuthorization: { .committed })
            }
        }

        func testCodexSwitchLongerInputSendsWithAnOversizedSavedHandover() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                await AgentSessionActor.run {
                    session.selectedAgent = .codexExec
                    session.selectedModelRaw = AgentModel.gpt61SolMedium.rawValue
                }
                let empty = try switchCarrier()
                let allowance = AgentProviderHandover.codexCarrierAllowance(composedInput: "short", parkedNote: nil)
                try await installSwitch(fixture, padding: allowance - empty.utf8.count - 1000)
                let text = String(repeating: "x", count: 20000)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("codex-long.json") }
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                vm.storeDraftText(for: session.tabID, text)
                let claim = try await composerClaim(fixture, text: text)
                let result = await vm.executeComposerSubmitAttempt(text: text, claim: claim)
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("the long message is sent") { !starts.isEmpty }
                XCTAssertEqual(starts.count, 1)
                let sent = try XCTUnwrap(starts.first)
                XCTAssertTrue(sent.contains(text))
                XCTAssertTrue(sent.hasPrefix("<repoprompt_provider_handover "))
                XCTAssertTrue(sent.contains("Source assistant"), "The newest history stays beside a long message")
                XCTAssertLessThan(sent.unicodeScalars.count, AgentProviderHandover.codexMaximumInputScalars)
            }
        }

        func testCodexSwitchPreviewAndSendAgreeForSameDraft() async throws {
            // Keep session and settings writes out of the file map both budgets include.
            try await withFixture(isolatedRepository: true) { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                try await AgentSessionActor.run {
                    let assistantIndex = try XCTUnwrap(session.items.firstIndex { $0.kind == .assistant })
                    _ = session.removeItem(at: assistantIndex)
                    session.providerSessionID = "existing-source-session"
                }
                fixture.window.promptManager.promptText = "Initial context from the workspace"
                await AgentSessionActor.run {
                    XCTAssertFalse(AgentSessionProviderInputRuntime.shouldIncludeInitialThreadContext(for: session))
                    XCTAssertTrue(AgentSessionProviderInputRuntime.shouldIncludeInitialThreadContext(for: session, assumeFreshProvider: true))
                }
                let draft = "continue the investigation"
                vm.storeDraftText(for: session.tabID, draft)
                let model = AgentModel.gpt61SolMedium.rawValue
                let opened = await vm.openProviderSwitchPreview(agent: .codexExec, model: model, tabID: session.tabID)
                let id = try XCTUnwrap(opened)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let selected = try XCTUnwrap(preview.selected)
                let rendered = await vm.providerSwitchPayload(id, mode: selected)
                let payload = try XCTUnwrap(rendered)
                XCTAssertTrue(try XCTUnwrap(preview.budget).fits(payload: payload, mode: selected))
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("codex-preview.json") }
                let applied = await vm.applyProviderSwitch(id)
                XCTAssertTrue(applied)
                let (initial, parkedFrame) = try await onSessionActor { () -> (String, String?) in
                    guard case let .success(preparation) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: draft) else {
                        XCTFail("The previewed draft must remain admissible")
                        throw CancellationError()
                    }
                    return try (XCTUnwrap(preparation?.initialThreadInput), session.selfCompactState.parkedNote?.frame)
                }
                XCTAssertTrue(initial.contains("<current_prompt_content>\nInitial context from the workspace\n</current_prompt_content>"))
                XCTAssertEqual(
                    preview.budget?.codexCarrierScalars,
                    AgentProviderHandover.codexCarrierAllowance(composedInput: initial, parkedNote: parkedFrame)
                )
                XCTAssertLessThanOrEqual((payload + "\n\n" + initial).unicodeScalars.count, AgentProviderHandover.codexMaximumInputScalars)
            }
        }

        func testSwitchAutoWakeContinuationAndPeriodicRefuseOnceWithoutDispatchOrRows() async throws {
            @AgentSessionActor
            final class SettlementTracker {
                var settlements = 0
                var sawAttempt = false
            }
            for periodic in [false, true] {
                for unconfirmed in [false, true] {
                    try await withFixture { fixture in
                        let session = fixture.sourceSession
                        await AgentSessionActor.run { session.selectedAgent = .openCode }
                        try await installSwitch(fixture)
                        let (endpoint, initialRows, tracker, signals, signalContinuation, observation) = try await AgentSessionActor.run {
                            if unconfirmed {
                                session.pendingHandoff.providerSwitchDelivery = .sending
                            } else {
                                session.appendItem(.user("accepted after cutoff", sequenceIndex: session.nextSequenceIndex))
                            }
                            session.installRunID(UUID())
                            let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                            let tracker = SettlementTracker()
                            let (signals, continuation) = AsyncStream<Void>.makeStream()
                            let observation = session.monitorReadinessChangePublisher.sink { _ in
                                continuation.yield(())
                            }
                            return (endpoint, session.items.map(\.id), tracker, signals, continuation, observation)
                        }
                        let observerTask = Task { @AgentSessionActor in
                            for await _ in signals {
                                if session.oversight.pendingAutoWake != nil {
                                    tracker.sawAttempt = true
                                } else if tracker.sawAttempt {
                                    tracker.settlements += 1
                                    tracker.sawAttempt = false
                                }
                            }
                        }
                        var rows = initialRows
                        do {
                            if periodic {
                                await onSessionActor {
                                    let attempt = AgentSessionLinkAutoWakeAttempt(
                                        wakeID: UUID(), observerEndpoint: endpoint, queueEpoch: nil, queueRevision: 0,
                                        wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                                        physicalOutcome: .notAttempted, phase: .scheduled, task: nil,
                                        stopFence: .init(session: session)
                                    )
                                    session.oversight.pendingAutoWake = attempt
                                    tracker.sawAttempt = true
                                    await fixture.viewModel.test_linkExecution.agentSessionLinkRunPeriodicAttempt(attempt, session: session)
                                    // A stale scheduled callback cannot reserve another attempt or start a loop.
                                    fixture.viewModel.test_linkExecution.agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
                                }
                            } else {
                                let waiting = Task { try await fixture.viewModel.waitForNextUserInstruction(tabID: session.tabID, timeoutSeconds: 10) }
                                try await AsyncTestWait.waitUntil("waiting continuation installed") {
                                    await AgentSessionActor.run { session.instructionContinuation != nil }
                                }
                                // The existing wait owner publishes its prompt row before wake admission.
                                rows = await AgentSessionActor.run { session.items.map(\.id) }
                                do {
                                    let attempt = try await publishSwitchWake(fixture, endpoint: endpoint) {
                                        tracker.sawAttempt = true
                                    }
                                    await attempt.task?.value
                                    await AgentSessionActor.run {
                                        XCTAssertNotNil(session.instructionContinuation, "Refusal must not resume the provider's held input")
                                        fixture.viewModel.test_linkExecution.agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
                                        session.oversight.autoWakeOnUpdates = false
                                        session.instructionTimeoutTask?.cancel()
                                        session.instructionWait?.timeoutTask = nil
                                        let continuation = session.instructionContinuation
                                        session.instructionWait = nil
                                        session.waitingPrompt = nil
                                        continuation?.resume(throwing: CancellationError())
                                    }
                                    _ = try? await waiting.value
                                } catch {
                                    await AgentSessionActor.run {
                                        session.instructionTimeoutTask?.cancel()
                                        session.instructionWait?.timeoutTask = nil
                                        session.instructionContinuation?.resume(throwing: CancellationError())
                                        session.instructionWait = nil
                                        session.waitingPrompt = nil
                                    }
                                    waiting.cancel()
                                    throw error
                                }
                            }
                            observation.cancel()
                            signalContinuation.finish()
                            await observerTask.value
                            let expectedRows = rows
                            await AgentSessionActor.run {
                                XCTAssertEqual(tracker.settlements, 1)
                                XCTAssertNil(session.oversight.pendingAutoWake)
                                XCTAssertEqual(session.items.map(\.id), expectedRows)
                                XCTAssertNil(session.agentTask)
                                XCTAssertNil(session.acpController)
                                XCTAssertNil(session.activeComposerSubmitAttempt)
                            }
                        } catch {
                            observation.cancel()
                            signalContinuation.finish()
                            await observerTask.value
                            throw error
                        }
                    }
                }
            }
        }

        func testIdleAutoWakeOwnsSendingPreparationUntilUnacceptedTerminalSettlement() async throws {
            // Keep approval-store startup snapshots from changing an unrelated preference
            // while this test deliberately suspends the required sending save.
            try await withFixture(sourceAutoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()) { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                let (payload, endpoint, release) = try await AgentSessionActor.run {
                    let payload = session.pendingHandoff.payload
                    session.installRunID(UUID())
                    let endpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                    return (payload, endpoint, AgentSessionLinkStopSignal<Void>())
                }
                var saving = false
                var started = false
                do {
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        if saved.pendingHandoffProviderSwitchDelivery == .sending, !saving {
                            saving = true
                            await release.value()
                        }
                        return fixture.rootURL.appendingPathComponent("wake-sending.json")
                    }
                    vm.test_providerSwitchStart = { outgoing, _, _ in
                        outgoing.beginRunAttempt(source: "test.switch.autoWake.unaccepted")
                        outgoing.runState = .running
                        await MainActor.run { started = true } // No physical acceptance: exercise the real terminal owner below.
                    }
                    let wake = try await publishSwitchWake(fixture, endpoint: endpoint)
                    try await AsyncTestWait.waitUntil("actual idle wake reaches its sending save") {
                        let hasWake = await AgentSessionActor.run { session.oversight.pendingAutoWake != nil }
                        return saving || !hasWake
                    }
                    guard saving else {
                        await AgentSessionActor.run { release.finish(()) }
                        return XCTFail("Fitting idle wake must reach the sending save")
                    }
                    try await onSessionActor {
                        XCTAssertEqual(session.oversight.pendingAutoWake?.phase, .preparingDispatch)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        XCTAssertNil(session.activeRunOwnership)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch?.autoWakeID, wake.wakeID)
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                        let busy = AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(session: session, endpointMatchesGrant: true, isClosing: false))
                        XCTAssertEqual(busy, .targetNotIdle, "An exact preparing wake is owned busy, not an orphan")
                        guard case .failure(.targetNotIdle) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "unrelated new input") else { return XCTFail("Concurrent input must see existing busy") }
                        let preparing = try XCTUnwrap(session.oversight.pendingAutoWake)
                        session.oversight.pendingAutoWake = .init(wakeID: UUID(), observerEndpoint: endpoint, queueEpoch: preparing.queueEpoch, queueRevision: 0, wakeFingerprint: preparing.wakeFingerprint, admissionBasis: preparing.admissionBasis, attemptedFingerprint: nil, physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil, stopFence: preparing.stopFence)
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session), "An unrelated preparing wake cannot own this proof")
                        session.oversight.pendingAutoWake = preparing
                        release.finish(())
                    }
                    try await AsyncTestWait.waitUntil("wake reaches replaced transport after sending save") {
                        let hasWake = await AgentSessionActor.run { session.oversight.pendingAutoWake != nil }
                        return started || !hasWake
                    }
                    guard started else { return XCTFail("The owned wake must continue after its save") }
                    await AgentSessionActor.run {
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                    }
                    let runService = await vm.test_initializeRunService()
                    await runService.test_publishNaturalCompletion(session)
                    await wake.task?.value
                    await AgentSessionActor.run {
                        XCTAssertNil(session.oversight.pendingAutoWake)
                        XCTAssertNil(session.pendingHandoff.providerSwitchDispatch)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertEqual(session.pendingHandoff.payload, payload)
                        XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                        let settled = AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(session: session, endpointMatchesGrant: true, isClosing: false))
                        XCTAssertEqual(settled, .providerSwitchUnconfirmed)
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "sent" })
                        XCTAssertNil(session.acpController)
                    }
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    throw error
                }
            }
        }

        func testSwitchReviewRefreshesAcceptedUndispatchedInputAndNextCarrierConsumesItOnce() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let original = await AgentSessionActor.run { session.pendingHandoff }
                let preparation = try await switchPreparation(fixture)
                let (attributed, fence) = await AgentSessionActor.run {
                    let attributed = AgentChatItem.user(
                        "accepted linked request, never executed",
                        sequenceIndex: session.nextSequenceIndex,
                        crossSessionAttribution: .init(sourceSessionID: UUID(), sourceName: "Observer", linkID: UUID())
                    )
                    session.appendItem(attributed)
                    return (attributed, AgentRunStartStopFence(session: session))
                }
                vm.test_setAgentSessionSaver { _, _, _ in
                    await AgentSessionActor.run { session.stopState.invalidateScheduledStarts() }
                    return fixture.rootURL.appendingPathComponent("source.json")
                }
                await onSessionActor {
                    let withheld = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation.accepting(attributed.id, session: session), session: session, stopFence: fence)
                    XCTAssertNil(withheld)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    guard case let .success(later?) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later input") else { return XCTFail("An undelivered request must not block the next message") }
                    XCTAssertEqual(later.cutoff, attributed.id)
                    XCTAssertTrue(later.handoverText.contains(attributed.text))
                }
                vm.test_setAgentSessionSaver { saved, _, _ in
                    XCTAssertTrue(saved.pendingHandoffPayload?.contains("accepted linked request, never executed") == true)
                    return fixture.rootURL.appendingPathComponent("source.json")
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let review = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(review.cutoff, attributed.id)
                XCTAssertEqual(try XCTUnwrap(review.source).provider, "source")
                vm.providerSwitchPreview?.selected = .history
                let applied = await vm.applyProviderSwitch(review.id)
                XCTAssertTrue(applied)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, attributed.id)
                    XCTAssertNotEqual(session.pendingHandoff.payload, original.payload)
                    XCTAssertNil(session.providerSessionID)
                    XCTAssertNil(session.codexConversationID)
                }
                let next = try await switchPreparation(fixture)
                try await onSessionActor {
                    let inserted = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(next, session: session, stopFence: .init(session: session))
                    let user = try XCTUnwrap(inserted?.user)
                    XCTAssertEqual(user.components(separatedBy: "<repoprompt_provider_handover ").count - 1, 1)
                    XCTAssertTrue(user.contains("accepted linked request, never executed"))
                    XCTAssertTrue(user.hasSuffix("\n\nordinary input"))
                    XCTAssertNil(session.agentTask)
                }
            }
        }

        func testOrphanReviewCancelThenSwitchStartsFreshWithUncertainInputOnlyAsHistory() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let (uncertain, slot, selectedAgent, selectedModelRaw) = await AgentSessionActor.run {
                    session.pendingHandoff.providerSwitchDelivery = .sending
                    session.providerSessionID = "uncertain-native"
                    session.codexConversationID = "stale-other-family"
                    session.codexRolloutPath = "/retained/native.jsonl"
                    let uncertain = AgentChatItem.user("uncertain previous input", sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(uncertain)
                    return (uncertain, session.pendingHandoff, session.selectedAgent, session.selectedModelRaw)
                }
                await vm.openProviderSwitchPreview(agent: selectedAgent, model: selectedModelRaw, tabID: session.tabID)
                vm.cancelProviderSwitchPreview()
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff, slot)
                    XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                }
                await vm.openProviderSwitchPreview(agent: selectedAgent, model: selectedModelRaw, tabID: session.tabID)
                let review = try XCTUnwrap(vm.providerSwitchPreview)
                vm.providerSwitchPreview?.selected = .history
                var retirements = 0
                vm.test_providerSwitchRetirement = { outgoing in
                    XCTAssertEqual(outgoing.providerSessionID, "uncertain-native")
                    await MainActor.run { retirements += 1 }
                }
                vm.test_setAgentSessionSaver { saved, _, _ in
                    XCTAssertNil(saved.providerSessionID)
                    XCTAssertNil(saved.codexConversationID)
                    XCTAssertNil(saved.codexRolloutPath)
                    XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .sending, "Another switch does not confirm the earlier message")
                    return fixture.rootURL.appendingPathComponent("fresh.json")
                }
                let applied = await vm.applyProviderSwitch(review.id)
                XCTAssertTrue(applied)
                XCTAssertEqual(retirements, 1)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, uncertain.id)
                    XCTAssertTrue(session.pendingHandoff.payload?.contains("<message role=\"user\">uncertain previous input</message>") == true)
                }
                var starts: [(user: String, thread: String?)] = []
                vm.test_providerSwitchStart = { outgoing, user, _ in
                    let start = (user, outgoing.providerSessionID)
                    await MainActor.run { starts.append(start) }
                }
                let result = await submitFromComposer(fixture, "ordinary input")
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("the new message starts") { !starts.isEmpty }
                XCTAssertEqual(starts.count, 1)
                XCTAssertNil(starts[0].thread)
                assertWarnsOnce(starts[0].user, history: "uncertain previous input", input: "ordinary input", "after another switch")
            }
        }

        func testSwitchApplyPreservesAllKindIdentityAndSavesCompleteTupleOnce() async throws {
            for kind in ["standalone", "overseer", "linked"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let captured = await AgentSessionActor.run {
                        if kind == "linked" {
                            session.parentSessionID = UUID()
                            session.createdByOverseerSessionID = UUID()
                            session.isMCPOriginated = true
                        }
                        session.organizationalParentID = UUID()
                        session.delegationScopeID = UUID()
                        let parent = session.parentSessionID
                        let creator = session.createdByOverseerSessionID
                        let organization = session.organizationalParentID
                        let delegation = session.delegationScopeID
                        let endpoint = vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID)
                        let worktrees = session.worktreeBindings
                        let merges = session.worktreeMergeOperations
                        let usage = session.providerTokenUsageByTurn
                        let audit = session.automationTurnAudit
                        let binding = session.currentRestorationBindingToken
                        session.providerSessionID = "source-native"
                        session.codexConversationID = "old-codex"
                        session.codexRolloutPath = "/unchanged-on-disk/rollout"
                        session.codexModel = "old"
                        session.codexReasoningEffort = "high"
                        session.contextUsageSnapshot = .init(used: 123, window: 200_000, confidence: .exact, source: .claudeUsageEvent)
                        return (parent, creator, organization, delegation, endpoint, worktrees, merges, usage, audit, binding)
                    }
                    var saves = 0
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        saves += 1
                        XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .ready)
                        XCTAssertNotNil(saved.pendingHandoffPayload)
                        XCTAssertNil(saved.providerSessionID)
                        XCTAssertNil(saved.codexConversationID)
                        return fixture.rootURL.appendingPathComponent("applied.json")
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let preview = try XCTUnwrap(vm.providerSwitchPreview)
                    let applied = await vm.applyProviderSwitch(preview.id)
                    XCTAssertTrue(applied)
                    XCTAssertEqual(saves, 1)
                    let expectedNotice = try "Provider changed from \(XCTUnwrap(preview.source).provider) / \(XCTUnwrap(preview.source).model) to OpenCode / unknown-window; handover: Full history."
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.currentRestorationBindingToken, captured.9)
                        XCTAssertEqual(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID), captured.4)
                        XCTAssertEqual(session.parentSessionID, captured.0)
                        XCTAssertEqual(session.createdByOverseerSessionID, captured.1)
                        XCTAssertEqual(session.organizationalParentID, captured.2)
                        XCTAssertEqual(session.delegationScopeID, captured.3)
                        XCTAssertEqual(session.worktreeBindings, captured.5)
                        XCTAssertEqual(session.worktreeMergeOperations, captured.6)
                        XCTAssertEqual(session.providerTokenUsageByTurn, captured.7)
                        XCTAssertEqual(session.automationTurnAudit, captured.8)
                        XCTAssertNil(session.contextUsageSnapshot)
                        XCTAssertNil(session.vouchedContextCount)
                        XCTAssertNil(session.codexRolloutPath)
                        XCTAssertNil(session.codexModel)
                        XCTAssertNil(session.codexReasoningEffort)
                        let notices = session.items.filter { $0.recoveryDiagnostic?.reason == "providerSwitch" }
                        XCTAssertEqual(notices.count, 1)
                        XCTAssertEqual(notices[0].text, expectedNotice)
                        XCTAssertNil(session.agentTask)
                    }
                }
            }
        }

        func testSwitchAfterFailedCodexTurnAppliesForTerminalThreadButNotLiveThread() async throws {
            let cases: [(status: CodexNativeSessionController.ThreadSnapshot.RuntimeStatus, applies: Bool)] = [
                (.systemError, true), (.notLoaded, true), (.active(activeFlags: []), false)
            ]
            for (status, applies) in cases {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let recorder = LifecycleRecorder()
                    let controller = LifecycleNoopCodexController(
                        recorder: recorder, snapshotLatestTurnStatus: .failed, snapshotRuntimeStatus: status
                    )
                    await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.runState = .failed
                        session.codexController = controller
                    }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("failed-codex.json") }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let preview = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertNil(preview.failure, "\(status)")
                    XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .clear, "\(status)")
                    let applied = await vm.applyProviderSwitch(preview.id)
                    XCTAssertEqual(applied, applies, "\(status)")
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, applies ? .openCode : .codexExec, "\(status)")
                        XCTAssertEqual(session.codexController == nil, applies, "\(status)")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, applies ? .ready : nil, "\(status)")
                    }
                    XCTAssertEqual(recorder.events.contains("codex:shutdown"), applies, "\(status)")
                    XCTAssertEqual(vm.providerSwitchPreview?.failure == nil, applies, "\(status)")
                }
            }
        }

        // MARK: Automatic switch

        private func automaticSwitch(
            _ fixture: Fixture, to agent: AgentProviderKind, model: String = "unknown-window",
            fence: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
        ) async throws -> AgentSessionLinkModelOutcome {
            let vm = fixture.viewModel
            let catalog = AgentModelCatalogRuntime.shared
            catalog.record([.init(
                rawValue: model, displayName: "Test model", description: nil, isPlaceholderDefault: false, isProviderDefault: false
            )], for: agent, generation: catalog.productionGeneration(for: agent))
            defer { catalog.invalidate(agent) }
            let candidate = try await automaticSwitchCandidate(fixture)
            return await onSessionActor {
                await vm.test_linkExecution.agentSessionLinkPerformSetModel(
                    to: candidate,
                    modelID: AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: model).rawValue,
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    availability: { .init(openCodeAvailable: true, antigravityAvailable: true) }, reauthorize: fence
                )
            }
        }

        private func automaticSwitchCandidate(_ fixture: Fixture) async throws -> AgentSessionLinkEndpointCandidate {
            let sessionID = try await AgentSessionActor.run { try XCTUnwrap(fixture.sourceSession.activeAgentSessionID) }
            return try XCTUnwrap(fixture.viewModel.agentSessionLinkCandidate(
                tabID: fixture.sourceTabID, sessionID: sessionID,
                tabName: "Target", isWindowClosing: false
            ))
        }

        private func linkedSend(
            _ fixture: Fixture, message: String, observerLive: @escaping @AgentSessionActor () -> Bool = { true }
        ) async throws -> AgentSessionLinkSendTransactionOutcome {
            let observer = DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let candidate = try await automaticSwitchCandidate(fixture)
            return await onSessionActor {
                await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSend(
                    to: candidate,
                    request: .init(
                        linkID: UUID(), linkGeneration: 1, observerEndpoint: observer,
                        observerDisplayName: "Planning", message: message, workflow: nil
                    ),
                    liveness: { .init(observerEndpointIsLive: observerLive(), targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    commitAuthorization: { .committed }
                )
            }
        }

        func testAutomaticSwitchAfterFailedCodexTurnRequiresATerminalReadableThread() async throws {
            let cases: [(status: CodexNativeSessionController.ThreadSnapshot.RuntimeStatus, applies: Bool)] = [
                (.systemError, true), (.notLoaded, true), (.active(activeFlags: []), false)
            ]
            for (status, applies) in cases {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    let recorder = LifecycleRecorder()
                    await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.permissionProfile = .mcpSafeDefaults
                        session.codexConversationID = "failed-thread"
                        session.runState = .failed
                        session.codexController = LifecycleNoopCodexController(
                            recorder: recorder, snapshotLatestTurnStatus: .failed, snapshotRuntimeStatus: status
                        )
                    }
                    fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("failed.json") }
                    let outcome = try await automaticSwitch(fixture, to: .openCode)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, applies ? .openCode : .codexExec, "\(status)")
                        XCTAssertEqual(session.codexConversationID, applies ? nil : "failed-thread", "\(status)")
                    }
                    XCTAssertEqual(recorder.events.contains("codex:shutdown"), applies, "\(status)")
                    if applies {
                        guard case .accepted = outcome else { return XCTFail("\(status): \(outcome)") }
                    } else {
                        guard case let .switchRefused(code, detail, _) = outcome else { return XCTFail("\(status): \(outcome)") }
                        XCTAssertEqual(code, "provider_switch_blocked", "The session already reads as sendable, so waiting would loop")
                        XCTAssertFalse(detail.contains("worktree"), detail)
                    }
                }
            }
        }

        func testAutomaticSwitchTwiceKeepsTheOriginalSourceAndCutoff() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("twice.json") }
                let cutoff = await AgentSessionActor.run {
                    session.selectedAgent = .claudeCode
                    session.permissionProfile = .mcpSafeDefaults
                    return session.items.last?.id
                }
                guard case .accepted = try await automaticSwitch(fixture, to: .codexExec) else { return XCTFail("first switch") }
                let first = try await AgentSessionActor.run {
                    try XCTUnwrap(session.pendingHandoff.payload.flatMap(ProviderSwitchCarrierDescriptor.init))
                }
                XCTAssertEqual(first.sourceProvider, AgentProviderKind.claudeCode.displayName)
                guard case .accepted = try await automaticSwitch(fixture, to: .openCode) else { return XCTFail("second switch") }
                try await AgentSessionActor.run {
                    let second = try XCTUnwrap(session.pendingHandoff.payload.flatMap(ProviderSwitchCarrierDescriptor.init))
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(second.sourceProvider, first.sourceProvider, "Codex never saw this history")
                    XCTAssertEqual(second.sourceModel, first.sourceModel)
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, cutoff)
                    // Build 88 reads the same fields and compares this text before it sends.
                    let marker = try XCTUnwrap(second.readableMarkers.first)
                    let last = try XCTUnwrap(marker.attributes["last"].flatMap(Int.init))
                    XCTAssertEqual(second.mode, "newest_turns")
                    XCTAssertEqual(second.readableMarkers.count, 1)
                    XCTAssertEqual(marker.attributes["first"], "0")
                    XCTAssertLessThan(last, session.transcript.turns.count)
                    let reference = try XCTUnwrap(fixture.viewModel.test_linkExecution.providerSwitchHistoryReference(session, destination: .openCode))
                    XCTAssertEqual(
                        marker.text.trimmingCharacters(in: .whitespacesAndNewlines),
                        AgentProviderHandover.readableHistoryInstruction(0 ... last, reference: reference)
                    )
                }
            }
        }

        /// The first provider's old thread lacks the turns the second one ran, so returning must not resume it.
        func testSwitchingAwayAndBackStartsANewThreadAfterAReload() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                    session.permissionProfile = .mcpSafeDefaults
                    session.providerSessionID = "first-thread"
                }
                guard case .accepted = try await automaticSwitch(fixture, to: .codexExec, model: "next") else { return XCTFail("away") }
                await AgentSessionActor.run {
                    XCTAssertNil(session.providerSessionID)
                    XCTAssertNil(session.codexConversationID)
                }
                // The second provider accepts a message and answers it in its own thread.
                let middle = try await switchPreparation(fixture, input: "asked in between")
                await onSessionActor {
                    let row = AgentChatItem.user("asked in between", sequenceIndex: session.nextSequenceIndex)
                    let accepted = middle.accepting(row.id, session: session)
                    session.appendItem(row)
                    let sent = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(accepted, session: session, stopFence: .init(session: session))
                    XCTAssertNotNil(sent)
                    session.installRunID(UUID())
                    let turn = session.beginRunAttempt(source: "test.switch.middle")
                    let dispatch = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
                    XCTAssertTrue(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatch))
                    vm.test_linkExecution.acceptAgentSessionLinkDispatch(
                        session: session, context: AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch), claim: nil
                    )
                    XCTAssertNil(session.pendingHandoff.providerSwitchDelivery, "Acceptance uses up the first handover")
                    session.codexConversationID = "second-thread"
                    session.appendItem(.assistant("answered in between", sequenceIndex: session.nextSequenceIndex))
                    session.endRunAttempt(ifCurrent: turn, source: "test.switch.middle.end")
                    session.runState = .completed
                }
                guard case .accepted = try await automaticSwitch(fixture, to: .openCode) else { return XCTFail("back") }
                await AgentSessionActor.run {
                    // Only what was saved may decide the next thread.
                    session.providerSessionID = "not from disk"
                    session.hasLoadedPersistedState = false
                }
                var starts: [(user: String, thread: String?, codex: String?)] = []
                vm.test_providerSwitchStart = { outgoing, user, _ in
                    let start = (user, outgoing.providerSessionID, outgoing.codexConversationID)
                    await MainActor.run { starts.append(start) }
                }
                let result = await submitFromComposer(fixture, "back again")
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("the message starts") { !starts.isEmpty }
                XCTAssertEqual(starts.count, 1)
                XCTAssertNil(starts[0].thread)
                XCTAssertNil(starts[0].codex)
                XCTAssertEqual(starts[0].user.components(separatedBy: "<repoprompt_provider_handover ").count, 2)
                for text in ["Source assistant", "asked in between", "answered in between"] {
                    XCTAssertTrue(starts[0].user.contains(text), text)
                }
                XCTAssertTrue(starts[0].user.hasSuffix("back again"))
            }
        }

        func testAutomaticSwitchWithoutHistoryStagesNothingAndTheNextSendIsAdmitted() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("empty.json") }
                await AgentSessionActor.run {
                    session.permissionProfile = .mcpSafeDefaults
                    session.setItemsSilently([], reason: .testOverride)
                    session.transcript = .empty
                }
                guard case let .accepted(receipt) = try await automaticSwitch(fixture, to: .openCode) else { return XCTFail("switch") }
                XCTAssertEqual(receipt.providerSwitch, .init(handover: nil, isSaved: true))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff, .init())
                }
                // The first switch leaves a notice row, which is not history either.
                guard case let .accepted(second) = try await automaticSwitch(fixture, to: .codexExec) else { return XCTFail("second switch") }
                XCTAssertEqual(second.providerSwitch, .init(handover: nil, isSaved: true))
                await onSessionActor {
                    XCTAssertEqual(session.pendingHandoff, .init())
                    XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.reason == "providerSwitch" }), 2)
                    let admission = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: session, input: "begin")
                    guard case .success = admission else { return XCTFail("An empty switch must not block the next send: \(admission)") }
                }
            }
        }

        /// Build 88 let the user choose what a handover carried. A second switch must not undo that choice.
        func testAutomaticSwitchKeepsASummaryChosenInAnEarlierVersion() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                fixture.viewModel.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("summary.json") }
                let staged = try await AgentSessionActor.run {
                    session.permissionProfile = .mcpSafeDefaults
                    let author = try AgentProviderHandover.Source(provider: "Original Agent", model: "original-model")
                    let summary = try AgentProviderHandover.summary(
                        "chosen summary", of: AgentProviderHandover.project(.empty), source: author, historyReference: nil
                    )
                    session.pendingHandoff = .init(
                        payload: AgentProviderHandover.render(summary), createdAt: Date(), sourceItemID: session.items.last?.id,
                        providerSwitchDelivery: .ready
                    )
                    return session.pendingHandoff
                }
                guard case let .accepted(receipt) = try await automaticSwitch(fixture, to: .openCode) else { return XCTFail("switch") }
                XCTAssertEqual(receipt.providerSwitch, .init(handover: "summary", isSaved: true))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.payload, staged.payload)
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, staged.sourceItemID)
                }
            }
        }

        /// Damaged saved text must not turn "the last message may have been acted on" into a clean start.
        func testSwitchingAwayKeepsTheUncertaintyWhenTheSavedHandoverIsUnusable() async throws {
            for (label, saved, hasMessage) in [("corrupt", "corrupt", true), ("missing", nil, true), ("no history", nil, false)] as [(String, String?, Bool)] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    var deliveries: [AgentProviderSwitchDelivery?] = []
                    fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                        if saved.agentKind == AgentProviderKind.codexExec.rawValue { deliveries.append(saved.pendingHandoffProviderSwitchDelivery) }
                        return fixture.rootURL.appendingPathComponent("unusable.json")
                    }
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                        session.permissionProfile = .mcpSafeDefaults
                        let notice = AgentChatItem.system(
                            "Switched.", sequenceIndex: 0, recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "applied", text: "Switched.")
                        )
                        session.setItemsSilently([notice], reason: .testOverride)
                        session.transcript = .empty
                        session.pendingHandoff = .init(payload: saved, createdAt: Date(), sourceItemID: notice.id, providerSwitchDelivery: .sending)
                        if hasMessage { session.appendItem(.user("uncertain message", sequenceIndex: session.nextSequenceIndex)) }
                    }
                    guard case .accepted = try await automaticSwitch(fixture, to: .codexExec, model: "next") else { return XCTFail("\(label): switch") }
                    XCTAssertFalse(deliveries.isEmpty, label)
                    XCTAssertTrue(deliveries.allSatisfy { $0 == .sending }, label)
                    let admission = await onSessionActor {
                        XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session), label)
                        return await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: session, input: "new message", renewed: true)
                    }
                    guard case let .success(preparation) = admission else { return XCTFail("\(label): \(admission)") }
                    let text = try XCTUnwrap(preparation?.handoverText)
                    XCTAssertTrue(text.contains(AgentSessionHandoffRuntime.undeliveredNote), label)
                    XCTAssertEqual(text.contains("uncertain message"), hasMessage, label)
                }
            }
        }

        /// The provider being left may hold the last message, so it stays history with a warning.
        func testSwitchingAwayFromAnUnconfirmedSwitchCarriesTheUncertainMessageAsHistory() async throws {
            for byPerson in [true, false] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    try await installUnconfirmedSwitch(fixture)
                    var saves: [(delivery: AgentProviderSwitchDelivery?, thread: String?)] = []
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        if saved.agentKind == AgentProviderKind.codexExec.rawValue {
                            saves.append((saved.pendingHandoffProviderSwitchDelivery, saved.providerSessionID))
                        }
                        return fixture.rootURL.appendingPathComponent("away.json")
                    }
                    await AgentSessionActor.run {
                        session.permissionProfile = .mcpSafeDefaults
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    }
                    if byPerson {
                        XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .codexExec, model: "next", tabID: session.tabID))
                        try await AsyncTestWait.waitUntil("picker finished") { vm.providerSwitchPreparation == nil }
                        XCTAssertNil(vm.providerSwitchPreview)
                    } else {
                        guard case .accepted = try await automaticSwitch(fixture, to: .codexExec, model: "next") else { return XCTFail("switch") }
                    }
                    XCTAssertFalse(saves.isEmpty)
                    XCTAssertTrue(saves.allSatisfy { $0.delivery == .sending && $0.thread == nil }, "The switch does not settle the message")
                    let (agent, wake, admission) = await onSessionActor {
                        let links = vm.test_linkExecution
                        let wake = await links.providerSwitchSendAdmission(session: session, input: "wake")
                        return await (
                            session.selectedAgent, wake,
                            links.providerSwitchSendAdmission(session: session, input: "new message", renewed: true)
                        )
                    }
                    guard case .failure(.providerSwitchUnconfirmed) = wake else { return XCTFail("Only a new message may carry it") }
                    XCTAssertEqual(agent, .codexExec)
                    guard case let .success(preparation) = admission else { return XCTFail("\(admission)") }
                    let text = try XCTUnwrap(preparation?.handoverText)
                    XCTAssertTrue(text.contains("uncertain message"))
                    XCTAssertTrue(text.contains(AgentSessionHandoffRuntime.undeliveredNote))
                }
            }
        }

        /// A failed native resume leaves a staged transcript that the handover can replace. A fork's
        /// staged context looks similar but is not in this transcript, so it must survive.
        func testAutomaticSwitchReplacesResumeRecoveryButNotForkContext() async throws {
            for isRecovery in [true, false] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("recovery.json") }
                    let staged = try await AgentSessionActor.run {
                        session.permissionProfile = .mcpSafeDefaults
                        if isRecovery {
                            let preparation = try XCTUnwrap(vm.test_handoff.prepareRecovery(
                                for: session, sourceTabName: "Source", transcriptXML: "<transcript>recovered</transcript>"
                            ))
                            XCTAssertNotNil(vm.test_handoff.stageRecovery(preparation, initialThreadContextBlock: nil))
                        } else {
                            session.pendingHandoff = .init(payload: "<forked_session>context</forked_session>", createdAt: Date())
                        }
                        return session.pendingHandoff
                    }
                    let outcome = try await automaticSwitch(fixture, to: .openCode)
                    if isRecovery {
                        guard case let .accepted(receipt) = outcome else { return XCTFail("\(outcome)") }
                        XCTAssertEqual(receipt.providerSwitch?.handover, "newest_turns")
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                            XCTAssertEqual(session.pendingHandoff.payload?.contains("restarted after a native resume failed"), false)
                        }
                    } else {
                        guard case .switchRefused("provider_switch_blocked", _, _) = outcome else { return XCTFail("\(outcome)") }
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingHandoff, staged)
                        }
                    }
                }
            }
        }

        /// The reviewed switch shares this rollback, and it does not stop for MCP control changes.
        func testSwitchRollbackKeepsAPermissionProfileThatChangedDuringTheSwitch() async throws {
            for change in ["none", "ended", "replaced"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    var saves = 0
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        return fixture.rootURL.appendingPathComponent("rollback.json")
                    }
                    let service = vm.providerBindingService
                    let (oldPolicy, oldLevel, sessionID) = try await AgentSessionActor.run {
                        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
                        let oldPolicy = service.subagentPermissionPolicy()
                        let oldLevel = service.providerSubagentPermissionLevel(for: .claude)
                        service.setSubagentPermissionPolicy(.custom)
                        service.setProviderSubagentPermissionLevel(.claude(.requireApproval), for: .claude)
                        session.selectedAgent = .claudeCode
                        return (oldPolicy, oldLevel, sessionID)
                    }
                    do {
                        let context = try await vm.mcpActivateControlContext(
                            forTabID: session.tabID, sessionID: sessionID, originatingConnectionID: nil
                        )
                        // Differs from both current policies, so each outcome below has its own value.
                        let captured = AgentProviderPermissionProfile.providerOverride(.claude(.autoApproveEdits))
                        await AgentSessionActor.run { session.permissionProfile = captured }
                        let approvalStore = vm.applyEditsApprovalStore
                        vm.test_providerSwitchBeforeSave = { session in
                            if change != "none" {
                                XCTAssertNotNil(vm.test_mcp.detachControlContext(
                                    session: session, expectedContext: context, approvalStore: approvalStore,
                                    cleanupRegistration: false, requireInactive: false, publishChanges: true
                                ))
                            }
                            if change == "replaced" {
                                session.mcpControlContext = context
                                session.permissionProfile = .providerOverride(.openCode(.fullAccess))
                            }
                            session.isInstallingHandoffWorktreeBindings = true
                        }
                        await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                        let previewID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                        let applied = await vm.applyProviderSwitch(previewID)
                        XCTAssertFalse(applied, change)
                        XCTAssertEqual(saves, 0, "The save must fail before writing")
                        let policy = AgentProviderPermissionProfile.providerOverride(.claude(.requireApproval))
                        let hasMCPControl = await AgentSessionActor.run {
                            XCTAssertEqual(session.selectedAgent, .claudeCode, change)
                            XCTAssertEqual(session.permissionProfile, change == "none" ? captured : change == "ended" ? .userConfigured : policy, change)
                            session.isInstallingHandoffWorktreeBindings = false
                            return session.mcpControlContext != nil
                        }
                        if hasMCPControl {
                            await vm.mcpDeactivateControlContext(sessionID: context.sessionID, cleanupSessionStore: true)
                        }
                        await AgentSessionActor.run {
                            service.setProviderSubagentPermissionLevel(oldLevel, for: .claude)
                            service.setSubagentPermissionPolicy(oldPolicy)
                        }
                    } catch {
                        await AgentSessionActor.run {
                            session.isInstallingHandoffWorktreeBindings = false
                            service.setProviderSubagentPermissionLevel(oldLevel, for: .claude)
                            service.setSubagentPermissionPolicy(oldPolicy)
                        }
                        throw error
                    }
                }
            }
        }

        func testAutomaticSwitchSurvivesReloadWithCompactedHistoryAndDeliversOnce() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                vm.test_setAgentSessionSaver { saved, workspace, _ in
                    try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
                }
                let (endpoint, parent, delegation, worktrees) = await AgentSessionActor.run {
                    let request = AgentChatItem.user("compacted original task", sequenceIndex: 0)
                    var turn = AgentTranscriptTurn(
                        request: .init(from: request), responseSpans: [], conclusionActivityID: nil,
                        terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp
                    )
                    turn.retentionTier = .condensed
                    turn.summary = .init(
                        requestText: nil, conclusionText: "retained conclusion", compactConclusionText: nil, middleSummaryText: nil,
                        toolCount: 0, notableToolNames: [], keyPaths: [], compactedActivityCount: 0, hadWarning: false, hadError: false
                    )
                    session.setItemsSilently([], reason: .testOverride)
                    session.transcript = AgentTranscript(turns: [turn])
                    session.nextSequenceIndex = 1
                    session.permissionProfile = .mcpSafeDefaults
                    session.organizationalParentID = UUID()
                    session.delegationScopeID = UUID()
                    return (
                        vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                        session.organizationalParentID,
                        session.delegationScopeID,
                        session.worktreeBindings
                    )
                }

                guard case .accepted = try await automaticSwitch(fixture, to: .openCode) else { return XCTFail("switch") }
                await AgentSessionActor.run {
                    XCTAssertEqual(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID), endpoint)
                    session.hasLoadedPersistedState = false
                }
                let restored = await vm.ensureSessionReady(tabID: session.tabID, reconnectActiveProviders: false)
                await AgentSessionActor.run {
                    XCTAssertEqual(restored.selectedAgent, .openCode)
                    XCTAssertEqual(restored.pendingHandoff.providerSwitchDelivery, .ready)
                }

                var inputs: [String] = []
                vm.test_providerSwitchStart = { _, input, _ in await MainActor.run { inputs.append(input) } }
                fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                guard case .delivered = try await linkedSend(fixture, message: "carry me") else { return XCTFail("send") }
                XCTAssertEqual(inputs.count, 1)
                XCTAssertTrue(inputs.first?.contains("retained conclusion") == true)
                XCTAssertTrue(inputs.first?.contains("carry me") == true)
                await AgentSessionActor.run {
                    XCTAssertEqual(restored.pendingHandoff.providerSwitchDelivery, .sending, "A second delivery needs review")
                    XCTAssertEqual(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID), endpoint, "Links stay bound")
                    XCTAssertEqual(restored.organizationalParentID, parent)
                    XCTAssertEqual(restored.delegationScopeID, delegation)
                    XCTAssertEqual(restored.worktreeBindings, worktrees)
                }
            }
        }

        func testSwitchRollbackRequiresPrewriteEvidenceAndRetirementCannotSaveEmptyContext() async throws {
            enum Fault: Error { case possibleWrite }
            for fault in ["prewrite", "possibleWrite"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (countVouch, windowVouch, context, rows) = await AgentSessionActor.run {
                        session.providerSessionID = "restore-source"
                        session.codexComputerUseArmingRequestID = UUID()
                        session.codexConversationID = "restore-codex"
                        session.codexRolloutPath = "/restore/path"
                        session.codexModel = "restore-model"
                        session.codexReasoningEffort = "high"
                        session.contextUsageSnapshot = .init(used: 4321, window: 200_000, confidence: .exact, source: .claudeUsageEvent)
                        session.noteLiveContextUsageReport(contextUsedTokens: 4321, promptTokens: nil, modelContextWindow: 200_000)
                        return (
                            session.vouchedContextCount,
                            session.vouchedContextWindow,
                            session.contextUsageSnapshot,
                            session.items.map(\.id)
                        )
                    }
                    let workspaceID = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspaceID)
                    var saves = 0
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        throw Fault.possibleWrite
                    }
                    vm.test_providerSwitchRetirement = { outgoing in
                        let result = await vm.test_persistence.flushSaveRequired(for: outgoing.tabID, workspaceID: workspaceID)
                        guard case .failure = result else { return XCTFail("Retirement must gate all incidental saves") }
                        XCTAssertEqual(outgoing.providerSessionID, "restore-source")
                        let currentSaves = await MainActor.run { saves }
                        XCTAssertEqual(currentSaves, 0)
                    }
                    vm.test_providerSwitchBeforeSave = { outgoing in
                        XCTAssertNil(outgoing.codexComputerUseArmingRequestID, "Provider detach must invalidate the original arming request")
                        if fault == "prewrite" { outgoing.isInstallingHandoffWorktreeBindings = true }
                    }
                    do {
                        await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                        let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                        let applied = await vm.applyProviderSwitch(id)
                        XCTAssertFalse(applied)
                        XCTAssertEqual(saves, fault == "prewrite" ? 0 : 1)
                        await AgentSessionActor.run {
                            XCTAssertNil(session.codexComputerUseArmingRequestID, "A failed switch must not revive the invalidated arming request")
                            if fault == "prewrite" {
                                XCTAssertEqual(session.providerSessionID, "restore-source")
                                XCTAssertEqual(session.codexConversationID, "restore-codex")
                                XCTAssertEqual(session.codexRolloutPath, "/restore/path")
                                XCTAssertEqual(session.codexModel, "restore-model")
                                XCTAssertEqual(session.codexReasoningEffort, "high")
                                XCTAssertEqual(session.contextUsageSnapshot, context)
                                XCTAssertEqual(session.vouchedContextCount, countVouch)
                                XCTAssertEqual(session.vouchedContextWindow, windowVouch)
                                XCTAssertNil(session.pendingHandoff.payload)
                                XCTAssertEqual(session.items.map(\.id), rows)
                            } else {
                                XCTAssertEqual(session.selectedAgent, .openCode)
                                XCTAssertNil(session.providerSessionID)
                                XCTAssertNotNil(session.pendingHandoff.payload)
                                XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.reason == "providerSwitch" }), 1)
                            }
                            session.isInstallingHandoffWorktreeBindings = false
                        }
                    } catch {
                        await AgentSessionActor.run { session.isInstallingHandoffWorktreeBindings = false }
                        throw error
                    }
                }
            }
        }

        func testSwitchBusyPreviewPendingPickerAndDiscardAreExplicitOnly() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let (agent, modelRaw) = await AgentSessionActor.run {
                    session.mcpFollowUpRunPending = true
                    return (session.selectedAgent, session.selectedModelRaw)
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let busy = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertNotNil(vm.providerSwitchPreviewBlocker(busy))
                let applied = await vm.applyProviderSwitch(busy.id)
                XCTAssertFalse(applied)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, agent)
                }
                vm.cancelProviderSwitchPreview()
                await AgentSessionActor.run { session.mcpFollowUpRunPending = false }
                XCTAssertTrue(vm.canSelectAgentInCurrentChat(.claudeCodeGLM), "Existing Claude-family continuity remains allowed")
                try await installSwitch(fixture)
                XCTAssertTrue(vm.providerSwitchPickerRequiresPreview(agent, session: session))
                XCTAssertTrue(vm.providerSwitchPickerRequiresPreview(.claudeCodeGLM, session: session))
                let slot = await AgentSessionActor.run { session.pendingHandoff }
                await vm.openProviderSwitchPreview(agent: agent, model: modelRaw, tabID: session.tabID)
                XCTAssertNil(vm.providerSwitchPreview?.wordLimit)
                let oldID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                await vm.generateProviderSwitchHandover(oldID)
                await AgentSessionActor.run { XCTAssertEqual(session.pendingHandoff, slot) }
                vm.cancelProviderSwitchPreview()
                await AgentSessionActor.run { XCTAssertEqual(session.pendingHandoff, slot) }
                let firstOpen = await vm.openProviderSwitchPreview(agent: agent, model: modelRaw, tabID: session.tabID)
                let replacementOpen = await vm.openProviderSwitchPreview(agent: agent, model: modelRaw, tabID: session.tabID)
                let staleDiscard = try await vm.applyProviderSwitch(XCTUnwrap(firstOpen), discard: true)
                XCTAssertFalse(staleDiscard, "A banner click's captured ID cannot discard a newer preview")
                await AgentSessionActor.run { XCTAssertEqual(session.pendingHandoff, slot) }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("discard.json") }
                let discarded = try await vm.applyProviderSwitch(XCTUnwrap(replacementOpen), discard: true)
                XCTAssertTrue(discarded)
                await AgentSessionActor.run {
                    XCTAssertNil(session.pendingHandoff.payload)
                    XCTAssertEqual(session.items.last?.text, "Pending handover discarded; chat history unchanged.")
                    XCTAssertEqual(session.selectedAgent, agent)
                }
            }
        }

        func testPickerSwitchesAndRetargetsPendingHandoverWithoutPresentingReview() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let tail = SwitchGate()
                defer { tail.open() }
                vm.test_providerSwitchRetirement = { _ in await tail.wait() }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("switch.json") }
                let observation = vm.$providerSwitchPreview.sink { XCTAssertNil($0) }
                defer { observation.cancel() }
                vm.storeDraftText(for: session.tabID, "already typed")
                XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .openCode, model: "first", tabID: session.tabID))
                XCTAssertTrue(vm.providerSwitchIsCompletingInBackground(session))
                XCTAssertEqual(vm.providerSwitchBannerProjection(forTabID: session.tabID)?.switchingTo, AgentProviderKind.openCode.displayName)
                XCTAssertNil(vm.providerSwitchMutation)
                try await AsyncTestWait.waitUntil("picker retirement") { tail.entered }
                XCTAssertTrue(vm.providerSwitchIsCompletingInBackground(session))
                XCTAssertEqual(vm.providerSwitchMutation?.phase, .detached)
                // Once detached the exact claimed transaction finishes on its original tab.
                vm.test_setCurrentTabIDOverride(UUID())
                tail.open()
                try await AsyncTestWait.waitUntil("picker saved") { vm.providerSwitchPreparation == nil }
                vm.test_setCurrentTabIDOverride(nil)
                XCTAssertFalse(vm.providerSwitchIsCompletingInBackground(session))
                XCTAssertNil(vm.providerSwitchBackgroundOutcome)
                XCTAssertEqual(tail.entries, 1)
                let cutoff = await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.selectedModelRaw, "first")
                    XCTAssertEqual(session.draftText, "already typed")
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    return session.pendingHandoff.sourceItemID
                }
                XCTAssertNotNil(cutoff)
                for agent in [AgentProviderKind.openCode, .codexExec] {
                    XCTAssertTrue(vm.requestProviderSwitchSelection(agent: agent, model: "next", tabID: session.tabID))
                    try await AsyncTestWait.waitUntil("picker retargeted") { vm.providerSwitchPreparation == nil }
                    XCTAssertNil(vm.providerSwitchBackgroundOutcome)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, agent)
                        XCTAssertEqual(session.selectedModelRaw, "next")
                        XCTAssertEqual(session.pendingHandoff.sourceItemID, cutoff)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
                observation.cancel()
                let review = try XCTUnwrap(vm.requestProviderSwitchBannerAction(forTabID: session.tabID, discard: false))
                let reviewed = await review.value
                XCTAssertTrue(reviewed)
                XCTAssertTrue(vm.providerSwitchPreview?.isReview == true)
                vm.cancelProviderSwitchPreview()
                let discard = try XCTUnwrap(vm.requestProviderSwitchBannerAction(forTabID: session.tabID, discard: true))
                let discarded = await discard.value
                XCTAssertTrue(discarded)
                XCTAssertNil(vm.providerSwitchPreview)
                await AgentSessionActor.run { XCTAssertNil(session.pendingHandoff.payload) }
            }
        }

        func testPendingHandoverBannerShowsSavedScopeOnlyForConfirmedDelivery() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let payload = try switchCarrier()
                for (mode, scope) in [("history", "the full history"), ("newest_turns", "recent turns"), ("summary", "a summary")] {
                    let provider = await AgentSessionActor.run {
                        session.pendingHandoff.payload = payload.replacingOccurrences(of: "mode=\"history\"", with: "mode=\"\(mode)\"")
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                        return session.selectedAgent.displayName
                    }
                    let banner = try XCTUnwrap(vm.providerSwitchBannerProjection(forTabID: session.tabID))
                    XCTAssertEqual(banner.pendingHandoverText, "Your next message to \(provider) includes \(scope).")
                }
                await AgentSessionActor.run {
                    session.pendingHandoff.providerSwitchDelivery = .sending
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                let unconfirmed = try XCTUnwrap(vm.providerSwitchBannerProjection(forTabID: session.tabID))
                XCTAssertTrue(unconfirmed.isUnconfirmed)
                XCTAssertNil(unconfirmed.pendingHandoverText)
            }
        }

        func testPickerStillAsksWhileComputerUseIsArmed() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let slot = await AgentSessionActor.run {
                    session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return session.pendingHandoff
                }
                vm.test_providerSwitchForceStop = { _ in XCTFail("The picker cannot stop a turn") }
                vm.test_providerSwitchRetirement = { _ in XCTFail("The picker must wait for a decision") }
                XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .openCode, model: "unknown-window", tabID: session.tabID))
                try await AsyncTestWait.waitUntil("picker offered review") { vm.providerSwitchPreview?.building == false }
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchPreviewAdmission(preview), .hard("computer_use_armed"))
                vm.cancelProviderSwitchPreview()
                await AgentSessionActor.run {
                    XCTAssertNil(session.pendingProviderPick)
                    XCTAssertEqual(session.pendingHandoff, slot)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    session.pendingCodexComputerUseActivation = nil
                }
            }
        }

        // MARK: A pick while the chat is busy

        private static let heldText = "held message"

        /// A Claude chat with every provider connected. Starts are recorded instead of launched.
        private func prepareClaudeChat(_ fixture: Fixture, runs: Bool) async throws -> RecordedStarts {
            let vm = fixture.viewModel, session = fixture.sourceSession
            let settings = fixture.window.promptManager.apiSettingsViewModel
            settings?.isClaudeCodeConnected = true
            settings?.isCodexConnected = true
            settings?.isOpenCodeConnected = true
            try await AsyncTestWait.waitUntil("provider availability") {
                vm.agentAvailabilityContext.claudeCodeAvailable && vm.agentAvailabilityContext.openCodeAvailable
            }
            let model = vm.defaultModelRaw(for: .claudeCode)
            let starts = recordStarts(fixture)
            await AgentSessionActor.run {
                session.selectedAgent = .claudeCode
                session.selectedModelRaw = model
                if runs { session.installRunID(UUID()) }
                session.runState = runs ? .running : .completed
                vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            }
            vm.updateBindingsFromSession(session)
            vm.test_providerSwitchForceStop = { _ in XCTFail("A pick cannot stop a turn") }
            return starts
        }

        /// Marks GLM as set up without touching a stored key.
        private func connectGLM(_ fixture: Fixture) async throws {
            let store = ClaudeCodeCompatibleBackendStore.shared, defaults = UserDefaults.standard
            let keys = [store.configuredDefaultsKey(for: .glmZAI), ClaudeCodeGLMIntegration.configuredDefaultsKey]
            let previous = keys.map { defaults.object(forKey: $0) }
            addTeardownBlock { @MainActor in
                for (key, value) in zip(keys, previous) {
                    defaults.set(value, forKey: key)
                }
            }
            store.setConfigured(true, for: .glmZAI)
            let settings = try XCTUnwrap(fixture.window.promptManager.apiSettingsViewModel)
            settings.compatibleBackendConfigs[.glmZAI] = ClaudeCodeCompatibleBackendID.glmZAI.defaultPreset
            settings.compatibleBackendSecretPresence[.glmZAI] = true
            settings.refreshAgentAvailability()
            try await AsyncTestWait.waitUntil("GLM is available") { fixture.viewModel.agentAvailabilityContext.zaiConfigured }
        }

        /// Picks OpenCode during a Claude turn, then presses Return with each message.
        private func pickDuringATurn(
            _ fixture: Fixture, messages: [String] = [heldText]
        ) async throws -> RecordedStarts {
            let vm = fixture.viewModel, session = fixture.sourceSession
            let starts = try await prepareClaudeChat(fixture, runs: true)
            try await pick(.openCode, in: fixture)
            for message in messages {
                let sent = await vm.enqueueComposerMessage(
                    tabID: session.tabID, rawDraftSnapshot: message, delivery: .steerWhenReady
                )
                XCTAssertEqual(sent, .queued)
            }
            XCTAssertTrue(starts.all.isEmpty)
            await AgentSessionActor.run {
                XCTAssertEqual(session.selectedAgent, .claudeCode)
                XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), messages)
                XCTAssertFalse(session.items.contains { messages.contains($0.text) })
            }
            return starts
        }

        /// A pick that has to wait returns at once.
        private func pick(_ agent: AgentProviderKind, in fixture: Fixture) async throws {
            let vm = fixture.viewModel, session = fixture.sourceSession
            XCTAssertTrue(vm.requestProviderSwitchSelection(agent: agent, model: vm.defaultModelRaw(for: agent), tabID: session.tabID))
            try await AsyncTestWait.waitUntil("the pick reaches the chat") {
                await AgentSessionActor.run { session.pendingProviderPick?.pick?.agent == agent }
            }
            XCTAssertNil(vm.providerSwitchPreview)
        }

        /// The last step of a turn's end.
        private func endTurn(_ fixture: Fixture, _ state: AgentSessionRunState = .completed) async {
            await AgentSessionActor.run {
                fixture.sourceSession.runState = state
                fixture.viewModel.test_handoff.turnSettled(fixture.sourceSession, state: state)
            }
        }

        private func waitForSwitch(_ fixture: Fixture, starts: RecordedStarts, count: Int) async throws {
            let vm = fixture.viewModel, session = fixture.sourceSession
            try await AsyncTestWait.waitUntil("the switch settles after \(count) starts", timeout: 10) {
                guard starts.all.count == count else { return false }
                return await AgentSessionActor.run {
                    vm.test_handoff.providerSwitchMutation == nil && session.pendingProviderPick == nil
                        && session.activeComposerSubmitAttempt == nil
                }
            }
            // Whatever is still on its way could start a message after this.
            await onSessionActor {
                await vm.test_linkExecution.drainPendingSendEffects(for: session)
                await vm.test_runtimeScope.messageDelivery.drain(for: ObjectIdentifier(session))
            }
            XCTAssertEqual(starts.all.count, count)
        }

        /// A finished switch writes a row too, with another outcome.
        private nonisolated static func explainsFailedSwitch(_ item: AgentChatItem) -> Bool {
            item.recoveryDiagnostic?.reason == "providerSwitch" && item.recoveryDiagnostic?.outcome == "failed"
        }

        /// The held message either started once or is back in the composer once, and only one provider is selected.
        private func assertHeldMessage(
            _ fixture: Fixture, _ starts: RecordedStarts, started: Bool, on agent: AgentProviderKind,
            reasons: Int = 0, _ label: String = ""
        ) async throws {
            try await waitForSwitch(fixture, starts: starts, count: started ? 1 : 0)
            if started { XCTAssertTrue(starts.first.user.hasSuffix(Self.heldText), label) }
            let session = fixture.sourceSession
            await AgentSessionActor.run {
                XCTAssertEqual(session.selectedAgent, agent, label)
                XCTAssertTrue(session.pendingInstructions.isEmpty, label)
                XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty, label)
                XCTAssertEqual(session.draftText, started ? "" : Self.heldText, label)
                XCTAssertEqual(session.items.count { $0.kind == .user && $0.text == Self.heldText }, started ? 1 : 0, label)
                XCTAssertEqual(session.items.count { Self.explainsFailedSwitch($0) }, reasons, label)
            }
        }

        func testAPickDuringATurnSendsTheQueuedMessageToTheNewProviderOnce() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture, messages: [Self.heldText, "later message"])
                await AgentSessionActor.run {
                    session.appendItem(.assistant("written after the pick", sequenceIndex: session.nextSequenceIndex))
                }
                await endTurn(fixture)
                try await waitForSwitch(fixture, starts: starts, count: 1)
                XCTAssertTrue(starts.first.user.contains("written after the pick"))
                XCTAssertTrue(starts.first.user.hasSuffix(Self.heldText))
                XCTAssertFalse(starts.first.user.contains("later message"))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), ["later message"])
                    XCTAssertEqual(session.draftText, "")
                }
            }
        }

        /// Location work ends without a turn end, so the pick must hear about it by itself.
        func testAPickWaitsForAChangingLocationThenApplies() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture)
                await AgentSessionActor.run { session.isChangingExecutionLocation = true }
                await endTurn(fixture)
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.pendingProviderPick)
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                    session.isChangingExecutionLocation = false
                }
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        // MARK: Every exit of a switch with a held message

        func testRefusedSwitchStartsTheHeldMessageOnTheOldProvider() async throws {
            let settings = GlobalSettingsStore.shared
            let wasEnabled = settings.optionalFeatures().isOn(.openCode)
            defer { settings.setFeatures([.openCode: wasEnabled]) }
            settings.setFeatures([.openCode: true])
            try await withFixture { fixture in
                fixture.viewModel.test_providerSwitchRetirement = { _ in XCTFail("A refused switch must not retire the source") }
                let starts = try await pickDuringATurn(fixture)
                settings.setFeatures([.openCode: false])
                await endTurn(fixture)
                try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, reasons: 1)
            }
        }

        func testRolledBackSwitchStartsTheHeldMessageOnTheOldProvider() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                fixture.viewModel.test_providerSwitchBeforeSave = { $0.isInstallingHandoffWorktreeBindings = true }
                let starts = try await pickDuringATurn(fixture)
                await AgentSessionActor.run {
                    let previous = session.onSourceItemsChanged
                    session.onSourceItemsChanged = { session, change in
                        previous?(session, change)
                        // The save works again by the time the failure is written down.
                        if session.items.last.map(Self.explainsFailedSwitch) == true {
                            session.isInstallingHandoffWorktreeBindings = false
                        }
                    }
                }
                await endTurn(fixture)
                try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, reasons: 1)
            }
        }

        /// The new provider may or may not be saved, so nothing is sent to it without the person.
        func testUnknownSaveReturnsTheHeldMessage() async throws {
            struct SaveFailure: Error {}
            try await withFixture { fixture in
                let starts = try await pickDuringATurn(fixture)
                fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                    if saved.agentKind == AgentProviderKind.openCode.rawValue { throw SaveFailure() }
                    return fixture.rootURL.appendingPathComponent("unknown.json")
                }
                await endTurn(fixture)
                try await assertHeldMessage(fixture, starts, started: false, on: .openCode, reasons: 1)
            }
        }

        func testStopDuringASwitchReturnsTheHeldMessageAndKeepsTheOldProvider() async throws {
            for whileRetiring in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    let gate = SwitchGate()
                    defer { gate.open() }
                    if whileRetiring {
                        vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                    } else {
                        vm.test_providerSwitchIdleProbe = { _ in await gate.wait() }
                    }
                    let starts = try await pickDuringATurn(fixture)
                    await endTurn(fixture)
                    try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                    let generation = await AgentSessionActor.run { session.stopState.cancellationGeneration }
                    let stop = Task { await vm.cancelAgentRun(tabID: session.tabID) }
                    try await AsyncTestWait.waitUntil("Stop reaches the chat") {
                        await AgentSessionActor.run { session.stopState.cancellationGeneration != generation }
                    }
                    gate.open()
                    await stop.value
                    try await assertHeldMessage(fixture, starts, started: false, on: .claudeCode, "retiring: \(whileRetiring)")
                }
            }
        }

        /// The new provider is on disk, and the app has not heard so yet. A restart finds what the person sees.
        func testStopAfterTheNewProviderIsSavedKeepsItAndReturnsTheHeldMessage() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                let unsentID = UUID(), root = fixture.rootURL
                let locate: AgentUnsentTextStore.Locate = {
                    WorkspaceSessionLocation(
                        AgentSessionWorkspaceDescriptor(id: unsentID, name: "Unsent", customStoragePath: root), root: root
                    )
                }
                await onSessionActor {
                    vm.test_drafts.unsentTextStore = AgentUnsentTextStore()
                    await vm.test_drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
                }
                let starts = try await pickDuringATurn(fixture)
                vm.test_setAgentSessionSaver { saved, workspace, _ in
                    let url = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
                    if saved.agentKind == AgentProviderKind.openCode.rawValue { await gate.wait() }
                    return url
                }
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the new provider is saved") { gate.entered }
                let generation = await AgentSessionActor.run { session.stopState.cancellationGeneration }
                let stop = Task { await vm.cancelAgentRun(tabID: session.tabID) }
                try await AsyncTestWait.waitUntil("Stop reaches the chat") {
                    await AgentSessionActor.run { session.stopState.cancellationGeneration != generation }
                }
                gate.open()
                await stop.value
                try await assertHeldMessage(fixture, starts, started: false, on: .openCode)

                let sessionID = try await onSessionActor {
                    session.isDirty = true
                    await vm.test_persistence.flushSave(for: session.tabID)
                    await vm.test_drafts.unsentTextStore.flushAll()
                    return try XCTUnwrap(session.activeAgentSessionID)
                }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                let saved = try XCTUnwrap(loaded)
                XCTAssertEqual(saved.agentKind, AgentProviderKind.openCode.rawValue)
                // A finished chat save takes the text over from the other file, so the two together have it once.
                let file = root.appendingPathComponent(AgentUnsentTextStore.filename)
                let unsent = FileManager.default.fileExists(atPath: file.path)
                    ? try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: file)) : [:]
                let copies = (saved.pendingComposerQueueRecovery ?? []) + unsent.values.joined()
                XCTAssertEqual(copies.map(\.text), [Self.heldText])

                // Reading them back as a restarted app does gives one draft to edit, and starts nothing.
                let workspace = fixture.workspace, tabID = session.tabID
                try await onSessionActor {
                    let prepared = try await AgentSessionDataService.shared.preparePersistedHydration(.init(
                        workspace: workspace, tabID: tabID, sessionID: sessionID, resolvedDisplayName: "Reopened",
                        hasPendingQuestionUI: false, isCompressedHistoryRevealed: false, initialPerformanceSnapshot: .empty
                    ))
                    let payload = try XCTUnwrap(prepared)
                    let scope = AgentSessionRuntimeStore().makeScope()
                    let reopened = scope.makeSession(tabID: tabID)
                    reopened.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspace.id))
                    scope.installSession(reopened)
                    scope.drafts.unsentTextStore = AgentUnsentTextStore()
                    await scope.drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
                    let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
                        reopened, in: scope, transition: reopened.persistentBindingTransitionToken()
                    ))
                    let applied = try XCTUnwrap(AgentSessionHydrationRuntime.apply(
                        payload, attempt: attempt,
                        selection: AgentSessionHydrationRuntime.selection(for: payload, availability: .current, codexDynamicModels: nil),
                        codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil), indexedPlacement: nil, usage: scope.usage
                    ))
                    XCTAssertTrue(applied.commitReadiness())
                    XCTAssertEqual(reopened.selectedAgent, .openCode)
                    XCTAssertEqual(reopened.draftText, Self.heldText)
                    XCTAssertTrue(reopened.pendingInstructions.isEmpty)
                }
            }
        }

        func testPassedDeadlineStartsTheHeldMessageOnTheOldProvider() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let probe = SwitchGate(), deadline = SwitchGate()
                defer {
                    probe.open()
                    deadline.open()
                }
                vm.test_providerSwitchIdleProbe = { _ in await probe.wait() }
                vm.test_providerSwitchDeadlineGates[.idleProbe] = { await deadline.wait() }
                vm.test_providerSwitchRetirement = { _ in XCTFail("An unconfirmed idle provider must not be retired") }
                let starts = try await pickDuringATurn(fixture)
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the switch waits for an idle provider") { probe.entered && deadline.entered }
                deadline.open()
                try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, reasons: 1)
                probe.open()
                try await AsyncTestWait.waitUntil("the late answer arrives") { probe.returned }
                try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, reasons: 1, "late answer")
            }
        }

        func testPickTakenBackDuringTheTurnLeavesTheQueueToTheTurnEnd() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture)
                _ = vm.requestProviderSwitchSelection(agent: .claudeCode, model: "", tabID: session.tabID)
                try await AsyncTestWait.waitUntil("the pick is gone") {
                    await AgentSessionActor.run { session.pendingProviderPick == nil }
                }
                await AgentSessionActor.run {
                    XCTAssertFalse(session.queueWaitsForProviderPick)
                    XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), [Self.heldText])
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                }
                XCTAssertTrue(starts.all.isEmpty)
            }
        }

        /// The turn has ended without starting the queue, so taking the pick back must start it.
        func testPickTakenBackAfterTheTurnStartsTheHeldMessageOnTheOldProvider() async throws {
            for duringSwitch in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    let gate = SwitchGate()
                    defer { gate.open() }
                    vm.test_providerSwitchIdleProbe = { _ in await gate.wait() }
                    vm.test_providerSwitchRetirement = { _ in XCTFail("A pick taken back must not retire the source") }
                    let starts = try await pickDuringATurn(fixture)
                    if !duringSwitch { await AgentSessionActor.run { session.isChangingExecutionLocation = true } }
                    await endTurn(fixture)
                    if duringSwitch { try await AsyncTestWait.waitUntil("the switch runs") { gate.entered } }
                    _ = vm.requestProviderSwitchSelection(agent: .claudeCode, model: "", tabID: session.tabID)
                    try await AsyncTestWait.waitUntil("the pick is taken back") {
                        await AgentSessionActor.run {
                            duringSwitch ? vm.test_handoff.providerSwitchMutation?.phase == .cancelled
                                : session.pendingProviderPick.map { $0.pick == nil } == true
                        }
                    }
                    await AgentSessionActor.run { session.isChangingExecutionLocation = false }
                    gate.open()
                    try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, "during the switch: \(duringSwitch)")
                }
            }
        }

        /// Another model of the current provider is a choice too, so the held message must start with it.
        func testAnotherModelOfTheCurrentProviderTakesThePickBackAndIsKept() async throws {
            for duringSwitch in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    let gate = SwitchGate()
                    defer { gate.open() }
                    vm.test_providerSwitchIdleProbe = { _ in await gate.wait() }
                    vm.test_providerSwitchRetirement = { _ in XCTFail("A pick taken back must not retire the source") }
                    let starts = try await pickDuringATurn(fixture)
                    if !duringSwitch { await AgentSessionActor.run { session.isChangingExecutionLocation = true } }
                    await endTurn(fixture)
                    if duringSwitch { try await AsyncTestWait.waitUntil("the switch runs") { gate.entered } }
                    let current = await AgentSessionActor.run { session.selectedModelRaw }
                    let other = try XCTUnwrap(
                        [AgentModel.claudeOpus55, .claudeSonnet55].map(\.rawValue).first { $0 != current }
                    )
                    _ = vm.requestProviderSwitchSelection(agent: .claudeCode, model: other, tabID: session.tabID)
                    try await AsyncTestWait.waitUntil("the other model is selected") {
                        await AgentSessionActor.run { session.selectedModelRaw == other }
                    }
                    XCTAssertTrue(starts.all.isEmpty)
                    await AgentSessionActor.run { session.isChangingExecutionLocation = false }
                    gate.open()
                    try await assertHeldMessage(fixture, starts, started: true, on: .claudeCode, "during the switch: \(duringSwitch)")
                    await AgentSessionActor.run { XCTAssertEqual(session.selectedModelRaw, other) }
                }
            }
        }

        /// Nothing announces that a Stop gave up. Until its deadline the text stays with the person, and after it Return works.
        func testReturnAfterATimedOutStopLetsTheWaitingPickGoOn() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture, messages: [])
                try await AgentSessionActor.run {
                    let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                    let stopID = UUID()
                    XCTAssertTrue(session.stopState.claimManagedStop(id: stopID, binding: binding))
                    session.stopState.markCleanupStarted(id: stopID, binding: binding)
                }
                await endTurn(fixture, .cancelled)
                let early = await vm.enqueueComposerMessage(
                    tabID: session.tabID, rawDraftSnapshot: Self.heldText, delivery: .steerWhenReady
                )
                XCTAssertEqual(early, .refused(message: "Stopping this run…"))
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.pendingProviderPick)
                    XCTAssertTrue(session.pendingInstructions.isEmpty)
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                    session.stopState.test_ageManagedStopClaim(by: AgentRunStopState.managedStopDeadlineSeconds + 1)
                }
                let sent = await vm.enqueueComposerMessage(
                    tabID: session.tabID, rawDraftSnapshot: Self.heldText, delivery: .steerWhenReady
                )
                XCTAssertEqual(sent, .queued)
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        /// Claude Code and GLM share a runtime, so without a switch the picker changes between them directly. While a switch
        /// runs, GLM is still another choice and must replace the first one.
        func testAnotherClaudeProviderReplacesARunningSwitch() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await pickDuringATurn(fixture)
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the first switch runs") { gate.entered }
                XCTAssertTrue(vm.canSelectAgentInCurrentChat(.claudeCodeGLM))
                let model = vm.defaultModelRaw(for: .claudeCodeGLM)
                XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .claudeCodeGLM, model: model, tabID: session.tabID))
                try await AsyncTestWait.waitUntil("GLM replaces the first pick") {
                    await AgentSessionActor.run { session.pendingProviderPick?.pick?.agent == .claudeCodeGLM }
                }
                gate.open()
                try await assertHeldMessage(fixture, starts, started: true, on: .claudeCodeGLM)
                XCTAssertEqual(starts.providers.map(\.agent), [.claudeCodeGLM])
                XCTAssertEqual(starts.providers.map(\.model), [model])
            }
        }

        func testReplacedPickStartsTheHeldMessageOnlyOnTheLastProvider() async throws {
            for duringSwitch in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let gate = SwitchGate()
                    defer { gate.open() }
                    vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                    try await connectGLM(fixture)
                    let starts = try await pickDuringATurn(fixture)
                    if duringSwitch {
                        await endTurn(fixture)
                        try await AsyncTestWait.waitUntil("the first switch runs") { gate.entered }
                    }
                    try await pick(.codexExec, in: fixture)
                    if !duringSwitch { await endTurn(fixture) }
                    gate.open()
                    try await assertHeldMessage(fixture, starts, started: true, on: .codexExec, "during the switch: \(duringSwitch)")
                    XCTAssertEqual(gate.entries, duringSwitch ? 2 : 1)
                }
            }
        }

        func testClosingDuringASwitchKeepsTheHeldMessageForTheNextLaunch() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await pickDuringATurn(fixture)
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                await AgentSessionActor.run { vm.test_runtimeScope.beginRetirement() }
                gate.open()
                try await AsyncTestWait.waitUntil("the switch ends") {
                    await AgentSessionActor.run { vm.test_handoff.providerSwitchMutation == nil }
                }
                XCTAssertTrue(starts.all.isEmpty)
                await AgentSessionActor.run {
                    XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), [Self.heldText])
                    XCTAssertFalse(session.items.contains { $0.text == Self.heldText })
                }
            }
        }

        /// Another chat now uses this tab. The held text belongs to the first one.
        func testReplacedChatNeverGetsTheHeldMessage() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await pickDuringATurn(fixture)
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                let rows = await AgentSessionActor.run {
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                    return session.items.count
                }
                gate.open()
                try await waitForSwitch(fixture, starts: starts, count: 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.draftText, "")
                    XCTAssertEqual(session.items.count, rows)
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                }
            }
        }

        /// A turn that ends through the real barrier, whatever happens to its result.
        func testEveryTerminalPublicationStillStartsTheHeldMessageOnce() async throws {
            for (label, publication) in [
                ("accepted", AgentRunTerminalPublicationResult.accepted(successorEpoch: nil)),
                ("stale", .stale), ("rejected", .rejected(reason: "test"))
            ] {
                try await withFixture { fixture in
                    let starts = try await pickDuringATurn(fixture)
                    let committed = try await commitTurn(fixture, publication: publication)
                    XCTAssertNil(try XCTUnwrap(committed, label).successorKind, label)
                    try await assertHeldMessage(fixture, starts, started: true, on: .openCode, label)
                }
            }
        }

        /// Claude can start another turn by itself. The switch waits for that one too.
        func testAnArrivingProviderTurnGoesBeforeTheSwitch() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture)
                try await commitTurn(fixture, publication: .accepted(successorEpoch: nil), providerTurnArrives: true)
                await AgentSessionActor.run {
                    XCTAssertTrue(session.mcpFollowUpRunPending)
                    XCTAssertNotNil(session.pendingProviderPick)
                    XCTAssertEqual(session.pendingInstructions.count, 1)
                    session.runState = .running
                    session.mcpFollowUpRunPending = false
                }
                XCTAssertTrue(starts.all.isEmpty)
                await endTurn(fixture)
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        @discardableResult
        private func commitTurn(
            _ fixture: Fixture, publication: AgentRunTerminalPublicationResult, providerTurnArrives: Bool = false
        ) async throws -> AgentRunTerminalCommitRevision? {
            let vm = fixture.viewModel, session = fixture.sourceSession
            return try await onSessionActor {
                let execution = try XCTUnwrap(vm.test_execution)
                vm.test_mcp.test_terminalPublicationOverride = { _, _, _ in publication }
                defer { vm.test_mcp.test_terminalPublicationOverride = nil }
                let ownership = session.beginRunAttempt(source: "test.pick")
                var binding = execution.hooks.bindTerminalSession(session)
                if providerTurnArrives { binding.hooks.deferQueuedFollowUp = { _ in true } }
                return await AgentRunTerminalCommitBarrier().commit(.init(
                    binding: binding, ownership: ownership, expectedRunID: session.runID, terminalState: .completed,
                    source: "test.pick", attachmentDisposition: .deleteFiles, finalizeNonCodexUsage: false,
                    supportsFollowUp: true, notifyTurnComplete: false,
                    providerDrainGeneration: session.providerTerminalDrainGeneration
                ))
            }
        }

        // MARK: The queue around a switch

        /// Messages written for a turn that failed or was stopped go back, but the choice of provider stays.
        func testFailedOrStoppedTurnReturnsTheQueueAndStillSwitches() async throws {
            for state in [AgentSessionRunState.failed, .cancelled] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    let starts = try await pickDuringATurn(fixture, messages: ["one", "two"])
                    await endTurn(fixture, state)
                    try await waitForSwitch(fixture, starts: starts, count: 0)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, .openCode, "\(state)")
                        XCTAssertEqual(session.draftText.split(separator: "\n"), ["one", "two"], "\(state)")
                        XCTAssertTrue(session.pendingInstructions.isEmpty, "\(state)")
                    }
                }
            }
        }

        func testQueueChangedDuringASwitchStartsWhateverIsFirstAtTheEnd() async throws {
            enum Change: CaseIterable { case removeFirst, removeAll, editFirst }
            for change in Change.allCases {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession, tab = session.tabID
                    let gate = SwitchGate()
                    defer { gate.open() }
                    vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                    let messages = change == .editFirst ? ["first"] : ["first", "second"]
                    let starts = try await pickDuringATurn(fixture, messages: messages)
                    await endTurn(fixture)
                    try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                    let ids = await AgentSessionActor.run { session.pendingInstructions.compactMap(\.queuedTurn?.id) }
                    for id in change == .removeAll ? ids : Array(ids.prefix(1)) {
                        let removed = await vm.cancelQueuedComposerMessage(tabID: tab, id: id)
                        XCTAssertTrue(removed, "\(change)")
                    }
                    if change == .editFirst {
                        let text = await AgentSessionActor.run { session.draftText }
                        XCTAssertEqual(text, "first")
                        let sent = await vm.enqueueComposerMessage(tabID: tab, rawDraftSnapshot: "first, edited", delivery: .steerWhenReady)
                        XCTAssertEqual(sent, .queued)
                    }
                    gate.open()
                    let expected: String? = switch change {
                    case .removeFirst: "second"
                    case .removeAll: nil
                    case .editFirst: "first, edited"
                    }
                    try await waitForSwitch(fixture, starts: starts, count: expected == nil ? 0 : 1)
                    if let expected { XCTAssertTrue(starts.first.user.hasSuffix("\n\n" + expected), "\(change)") }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, .openCode, "\(change)")
                        XCTAssertTrue(session.pendingInstructions.isEmpty, "\(change)")
                        XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == "first" }, "\(change)")
                    }
                }
            }
        }

        func testReturnDuringASwitchJoinsTheQueueAndStartsOnTheNewProvider() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await pickDuringATurn(fixture, messages: [])
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                await AgentSessionActor.run { XCTAssertTrue(vm.test_runtimeHost.w25ReturnMustWait(for: session)) }
                vm.storeDraftText(for: session.tabID, Self.heldText)
                let sent = await vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: Self.heldText, delivery: .steerWhenReady)
                XCTAssertEqual(sent, .queued)
                await AgentSessionActor.run {
                    let rows = session.userQueuedComposerMessages(canPromote: { _ in false })
                    XCTAssertEqual(rows.count, 1, "The person sees it waiting")
                    XCTAssertEqual(session.draftText, "")
                }
                gate.open()
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        /// The view latches while a message is sent. A switch sends nothing, so Return, Queue and the row's button still work.
        func testReturnQueueAndCancelWorkInTheRenderedComposerDuringASwitch() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await pickDuringATurn(fixture, messages: [])
                await endTurn(fixture)
                try await AsyncTestWait.waitUntil("the switch runs") { gate.entered }
                try await withRenderedComposer(fixture) { host, editor in
                    func waitForQueue(_ expected: [String], _ text: String) async throws {
                        try await AsyncTestWait.waitUntil("the queue is \(expected) and the editor has “\(text)”") { @MainActor in
                            host.layoutSubtreeIfNeeded()
                            guard editor.string == text, !vm.ui.composer.hasPendingSubmission(tabID: session.tabID),
                                  self.cancelButtons(in: host).count == expected.count else { return false }
                            return await AgentSessionActor.run {
                                session.pendingInstructions.compactMap(\.queuedTurn?.displayText) == expected && session.draftText == text
                            }
                        }
                    }
                    try await AsyncTestWait.waitUntil("the composer can queue") {
                        host.layoutSubtreeIfNeeded()
                        return vm.ui.composer.props.canQueueWhileRunning
                    }
                    editor.insertText("by Return", replacementRange: NSRange(location: 0, length: 0))
                    XCTAssertTrue(pressReturn(in: editor))
                    try await waitForQueue(["by Return"], "")

                    editor.insertText("by Queue", replacementRange: NSRange(location: 0, length: 0))
                    XCTAssertTrue(try XCTUnwrap(editor.queueReturnHandler)())
                    editor.insertText("still typing", replacementRange: NSRange(location: 0, length: 0))
                    try await waitForQueue(["by Return", "by Queue"], "still typing")

                    let cancel = try XCTUnwrap(cancelButtons(in: host).first)
                    XCTAssertEqual(cancel.accessibilityPerformPress?(), true)
                    try await waitForQueue(["by Queue"], "by Return\nstill typing")
                }
                XCTAssertTrue(starts.all.isEmpty)
                gate.open()
                try await waitForSwitch(fixture, starts: starts, count: 1)
                XCTAssertTrue(starts.first.user.hasSuffix("by Queue"))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertTrue(session.pendingInstructions.isEmpty)
                    XCTAssertEqual(session.draftText, "by Return\nstill typing")
                }
            }
        }

        /// The key press follows the click before the view has drawn anything new, either at once or when the switch already
        /// has the composer. The message is for the picked provider.
        func testReturnRightAfterAPickWaitsForThePickedProvider() async throws {
            for afterTheSwitchStarts in [false, true] {
                try await assertReturnWaitsForThePickedProvider(afterTheSwitchStarts: afterTheSwitchStarts)
            }
        }

        private func assertReturnWaitsForThePickedProvider(afterTheSwitchStarts: Bool) async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                let gate = SwitchGate()
                defer { gate.open() }
                vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                let starts = try await prepareClaudeChat(fixture, runs: false)
                try await withRenderedComposer(fixture) { host, editor in
                    try await AsyncTestWait.waitUntil("the composer can send") {
                        host.layoutSubtreeIfNeeded()
                        return vm.ui.composer.props.canSendWithCurrentProvider && vm.ui.composer.props.selectedAgent == .claudeCode
                    }
                    editor.insertText(Self.heldText, replacementRange: NSRange(location: 0, length: 0))
                    XCTAssertTrue(vm.requestProviderSwitchSelection(
                        agent: .openCode, model: vm.defaultModelRaw(for: .openCode), tabID: session.tabID
                    ))
                    if afterTheSwitchStarts {
                        // Holding the main thread here keeps the view from drawing until the key press.
                        let deadline = Date().addingTimeInterval(5)
                        while session.liveProjectionMirror()?.providerSwitchHoldsComposer != true, Date() < deadline {
                            usleep(1000)
                        }
                        XCTAssertEqual(session.liveProjectionMirror()?.providerSwitchHoldsComposer, true)
                        XCTAssertFalse(vm.ui.composer.props.returnMustWait, "The view must still show the chat before the switch")
                    }
                    XCTAssertTrue(pressReturn(in: editor))
                    try await AsyncTestWait.waitUntil("the message waits for the switch") {
                        guard gate.entered else { return false }
                        return await AgentSessionActor.run {
                            session.pendingInstructions.compactMap(\.queuedTurn?.displayText) == [Self.heldText]
                        }
                    }
                }
                XCTAssertTrue(starts.all.isEmpty)
                gate.open()
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        /// SwiftUI builds the accessibility tree only for a window that looks active.
        private final class ActiveWindow: NSWindow {
            override var isKeyWindow: Bool {
                true
            }

            override var isMainWindow: Bool {
                true
            }
        }

        /// The chat window's own input bar, off screen.
        private func withRenderedComposer(
            _ fixture: Fixture, _ body: @MainActor (NSView, AttachmentAwareTextView) async throws -> Void
        ) async throws {
            let vm = fixture.viewModel, tabID = fixture.sourceTabID
            let app = NSApplication.shared
            let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
            app.accessibilitySetValue(true, forAttribute: enhanced)
            defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
            let window = ActiveWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            let host = NSHostingView(rootView: PickerResetBacking { resetTrigger in
                AgentInputBar(
                    agentModeVM: vm, composerUI: vm.ui.composer, statusPillsUI: vm.ui.statusPills,
                    oracleViewModel: fixture.window.oracleViewModel,
                    promptManager: fixture.window.promptManager, workspaceSearchService: fixture.window.workspaceSearchService,
                    selectionCoordinator: fixture.window.selectionCoordinator, runtimeVM: AgentRuntimeSidebarViewModel(),
                    windowID: fixture.window.windowID, currentTabID: tabID,
                    resetTextFieldTrigger: resetTrigger, composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0)
                )
            }.environment(\.agentModePerfRecorder, AppAgentModePerfRecorder()))
            window.contentView = host
            window.orderFront(nil)
            defer {
                window.orderOut(nil)
                window.contentView = nil
                window.close()
            }
            try await AsyncTestWait.waitUntil("the composer is on screen") {
                host.layoutSubtreeIfNeeded()
                return self.findPickerEditor(in: host)?.window === window
            }
            let editor = try XCTUnwrap(findPickerEditor(in: host))
            XCTAssertTrue(window.makeFirstResponder(editor))
            try await body(host, editor)
        }

        private func pressReturn(in editor: AttachmentAwareTextView) -> Bool {
            editor.delegate?.textView?(editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) == true
        }

        /// One for each queued message, in order.
        private func cancelButtons(in host: NSView) -> [AnyObject] {
            func descendants(_ parent: AnyObject) -> [AnyObject] {
                (parent.accessibilityChildren?() ?? []).map { $0 as AnyObject }.flatMap { [$0] + descendants($0) }
            }
            return descendants(host).filter { $0.accessibilityLabel?() == "Cancel" }
        }

        func testHeldMessageStartsBeforeALinkedOne() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture)
                let linked = RecordedStarts()
                let isQueued = await AgentSessionActor.run {
                    session.enqueueDirectFollowUp(.user("linked message")) {
                        await MainActor.run { linked.all = starts.all }
                    }
                }
                XCTAssertTrue(isQueued)
                await endTurn(fixture)
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
                await AgentSessionActor.run {
                    XCTAssertTrue(session.hasDirectFollowUps, "The turn carrying the handover comes first")
                    // The recorded start never ends its turn.
                    session.pendingHandoff = .init()
                    session.noteMonitorObservationInputsChanged()
                }
                try await AsyncTestWait.waitUntil("the linked message goes on") {
                    await AgentSessionActor.run { !session.hasDirectFollowUps }
                }
                XCTAssertEqual(linked.all.count, 1, "The held message had already started")
            }
        }

        /// The steer was accepted for the old provider, so the old provider must get it first.
        func testASwitchWaitsWhileASteerIsQueued() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                let starts = try await pickDuringATurn(fixture)
                await AgentSessionActor.run {
                    session.pendingClaudeSteeringInstructions = [.init(
                        id: UUID(), targetRunID: nil, targetRunAttemptID: nil, providerText: "steer", attachments: [],
                        taggedFileAttachments: [], draftText: "steer", optimisticUserItemID: nil, createdAt: Date()
                    )]
                }
                await endTurn(fixture)
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.pendingProviderPick)
                    XCTAssertNil(fixture.viewModel.test_handoff.providerSwitchMutation)
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                }
                XCTAssertTrue(starts.all.isEmpty)
                await AgentSessionActor.run { session.pendingClaudeSteeringInstructions = [] }
                try await assertHeldMessage(fixture, starts, started: true, on: .openCode)
            }
        }

        func testArmingComputerUseTakesTheWaitingPickBack() async throws {
            try await withFixture { fixture in
                let session = fixture.sourceSession
                _ = try await pickDuringATurn(fixture)
                await AgentSessionActor.run {
                    session.codexComputerUseArmingRequestID = UUID()
                    XCTAssertNil(session.pendingProviderPick)
                    XCTAssertFalse(session.queueWaitsForProviderPick)
                    XCTAssertEqual(session.pendingInstructions.count, 1)
                    session.codexComputerUseArmingRequestID = nil
                }
            }
        }

        func testPickerRejectsDestinationDisabledBeforeRetirement() async throws {
            try await assertPickerRejectsDisabledDestination(duringRetirement: false)
        }

        func testPickerRejectsDestinationDisabledDuringRetirement() async throws {
            try await assertPickerRejectsDisabledDestination(duringRetirement: true)
        }

        private func assertPickerRejectsDisabledDestination(duringRetirement: Bool) async throws {
            let settings = GlobalSettingsStore.shared
            let wasEnabled = settings.optionalFeatures().isOn(.openCode)
            defer { XCTAssertTrue(settings.setFeatures([.openCode: wasEnabled])) }
            XCTAssertTrue(settings.setFeatures([.openCode: true]))
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let source = await AgentSessionActor.run {
                    (agent: session.selectedAgent, model: session.selectedModelRaw, handoff: session.pendingHandoff)
                }
                let gate = SwitchGate()
                defer { gate.open() }
                if duringRetirement {
                    vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                } else {
                    vm.test_providerSwitchIdleProbe = { _ in await gate.wait() }
                    vm.test_providerSwitchRetirement = { _ in XCTFail("Disabled destination must not retire the source") }
                }
                vm.test_providerSwitchBeforeSave = { _ in XCTFail("Disabled destination must not be staged") }
                XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .openCode, model: "destination", tabID: session.tabID))
                try await AsyncTestWait.waitUntil("picker paused") { gate.entered }
                XCTAssertEqual(vm.providerSwitchMutation?.phase, duringRetirement ? .detached : .preparing)
                XCTAssertTrue(settings.setFeatures([.openCode: false]))
                gate.open()
                try await AsyncTestWait.waitUntil("picker released") { vm.providerSwitchPreparation == nil }
                XCTAssertNil(vm.providerSwitchMutation)
                XCTAssertNil(vm.providerSwitchPreview)
                XCTAssertFalse(vm.providerSwitchIsCompletingInBackground(session))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.count { $0.text.hasPrefix("Couldn't switch to OpenCode.") }, 1)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    XCTAssertEqual(session.selectedAgent, source.agent)
                    XCTAssertEqual(session.selectedModelRaw, source.model)
                    XCTAssertEqual(session.pendingHandoff, source.handoff)
                }
            }
        }

        /// The pick belongs to its chat. Only a different chat behind the same tab cancels it.
        func testPickerFinishesDespiteDriftUnlessTheChatWasReplaced() async throws {
            for drift in ["tab", "binding", "revision", "draft"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("drift.json") }
                    let gate = SwitchGate()
                    defer {
                        gate.open()
                        vm.test_setCurrentTabIDOverride(nil)
                    }
                    vm.test_providerSwitchRetirement = { _ in await gate.wait() }
                    XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .openCode, model: "destination", tabID: session.tabID))
                    try await AsyncTestWait.waitUntil("picker paused for \(drift)") { gate.entered }
                    let rows = await AgentSessionActor.run { session.items.count }
                    switch drift {
                    case "tab": vm.test_setCurrentTabIDOverride(UUID())
                    case "draft":
                        vm.storeDraftText(for: session.tabID, "changed while switching")
                        await vm.w25_drainPendingDraftWrites()
                    default:
                        await AgentSessionActor.run {
                            if drift == "binding" {
                                session.testInstallPersistentSessionBinding(sessionID: UUID())
                            } else {
                                session.appendItem(.assistant("late output", sequenceIndex: session.nextSequenceIndex))
                            }
                        }
                    }
                    gate.open()
                    try await AsyncTestWait.waitUntil("picker released") { vm.providerSwitchPreparation == nil }
                    XCTAssertNil(vm.providerSwitchMutation)
                    XCTAssertNil(vm.providerSwitchPreview)
                    let admission = await onSessionActor {
                        XCTAssertNil(session.activeComposerSubmitAttempt, drift)
                        XCTAssertEqual(session.selectedAgent == .openCode, drift != "binding", drift)
                        XCTAssertEqual(session.pendingHandoff.payload == nil, drift == "binding", drift)
                        if drift == "binding" { XCTAssertEqual(session.items.count, rows, "Nothing is written into the other chat") }
                        if drift == "draft" { XCTAssertEqual(session.draftText, "changed while switching") }
                        return await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "next")
                    }
                    if drift == "revision" {
                        guard case let .success(preparation) = admission else { return XCTFail("\(admission)") }
                        XCTAssertEqual(preparation?.handoverText.contains("late output"), true)
                    }
                }
            }
        }

        private nonisolated static func cursorCatalog(model: String, efforts: [String]) -> ACPDiscoveredSessionModels {
            let definition = ACPModelParameterDefinition(
                kind: .thinking, configID: "effort", displayName: "Effort",
                choices: efforts.map { .init(rawValue: $0, displayName: $0.capitalized) },
                currentValueRaw: "low"
            )
            return .init(
                options: [.init(rawValue: model, displayName: "Grok 4.6", description: nil, isDefault: false)],
                currentModelRaw: model, modelParameterSets: [.init(baseModelRaw: model, parameters: [definition])]
            )
        }

        func testPickerReleasesClaimWhenCursorDiscoveryRemovesRequestedEffort() async throws {
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
            let registry = AgentModelCatalogRuntime.shared.acpRegistry
            registry.test_reset(providerID: .cursor)
            defer { registry.test_reset(providerID: .cursor) }
            let model = "grok-4.6"
            let high = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: model, kind: .thinking, configID: "effort", valueRaw: "high")
            for afterRetirement in [false, true] {
                registry.updateDiscoveredModels(Self.cursorCatalog(model: model, efforts: ["low", "high"]), for: .cursor)
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let source = await AgentSessionActor.run {
                        (agent: session.selectedAgent, model: session.selectedModelRaw, parameters: session.acpModelParameterSelections, token: session.composerSubmissionToken)
                    }
                    vm.test_providerSwitchIdleProbe = { _ in
                        if !afterRetirement { registry.updateDiscoveredModels(Self.cursorCatalog(model: model, efforts: ["low", "medium"]), for: .cursor) }
                    }
                    vm.test_providerSwitchRetirement = { _ in
                        XCTAssertTrue(afterRetirement, "Invalid Cursor intent must not retire the source")
                        registry.updateDiscoveredModels(Self.cursorCatalog(model: model, efforts: ["low", "medium"]), for: .cursor)
                    }
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        XCTAssertNotEqual(saved.agentKind, AgentProviderKind.cursor.rawValue)
                        return fixture.rootURL.appendingPathComponent("cursor.json")
                    }
                    XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .cursor, model: model, tabID: session.tabID, cursorParameterIntent: .select(high)))
                    try await AsyncTestWait.waitUntil("invalidated Cursor choice refused") { vm.providerSwitchPreparation == nil }
                    let replacement = try XCTUnwrap(ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: model)?.definition(configID: "effort"))
                    XCTAssertNotNil(replacement.choice(matching: "medium"))
                    XCTAssertNil(replacement.choice(matching: "high"))
                    XCTAssertNil(vm.providerSwitchMutation)
                    XCTAssertNil(vm.providerSwitchPreview)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.items.last?.text, "Couldn't switch to Cursor. That model no longer offers this setting.")
                        XCTAssertNotEqual(session.composerSubmissionToken, source.token, "The switch must reach claim acquisition")
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        XCTAssertEqual(session.selectedAgent, source.agent)
                        XCTAssertEqual(session.selectedModelRaw, source.model)
                        XCTAssertEqual(session.acpModelParameterSelections, source.parameters)
                        XCTAssertNil(session.pendingHandoff.payload)
                    }
                }
            }
        }

        func testCursorModelMenuVariantsStayTransientUntilSwitchAndRollbackWithTuple() async throws {
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
            AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor)
            defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor) }
            let model = "grok-4.6"
            AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(Self.cursorCatalog(model: model, efforts: ["low", "high"]), for: .cursor)
            let low = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: model, kind: .thinking, configID: "effort", valueRaw: "low")
            let high = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: model, kind: .thinking, configID: "effort", valueRaw: "high")
            for clear in [false, true] {
                for prewrite in [false, true] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        try await installSwitch(fixture)
                        let (sourceAgent, sourceModel, slot) = await AgentSessionActor.run {
                            session.acpModelParameterSelections = [low]
                            return (session.selectedAgent, session.selectedModelRaw, session.pendingHandoff)
                        }
                        let intent: AgentModeViewModel.ProviderSwitchCursorParameterIntent = clear ? .clear(low.identity) : .select(high)
                        await vm.openProviderSwitchPreview(agent: .cursor, model: model, tabID: session.tabID, cursorParameterIntent: intent)
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.acpModelParameterSelections, [low])
                            XCTAssertEqual(session.selectedAgent, sourceAgent)
                        }
                        XCTAssertEqual(vm.providerSwitchPreview?.model, model)
                        vm.cancelProviderSwitchPreview()
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingHandoff, slot)
                            XCTAssertEqual(session.acpModelParameterSelections, [low], "Cancel never writes variant intent")
                        }
                        let expected = clear ? [] : [high]
                        var savedTuples: [AgentSession] = []
                        let saveURL = fixture.rootURL.appendingPathComponent("cursor-variant.json")
                        vm.test_setAgentSessionSaver { saved, _, _ in
                            savedTuples.append(saved)
                            return saveURL
                        }
                        // Teardown may save the restored source after a prewrite refusal. Retire
                        // this assertion/capture boundary before fixture teardown can suspend.
                        defer { vm.test_setAgentSessionSaver { _, _, _ in saveURL } }
                        vm.test_providerSwitchBeforeSave = { if prewrite { $0.isInstallingHandoffWorktreeBindings = true } }
                        do {
                            XCTAssertTrue(vm.requestProviderSwitchSelection(agent: .cursor, model: model, tabID: session.tabID, cursorParameterIntent: intent))
                            try await AsyncTestWait.waitUntil("Cursor variant switch settled") { vm.providerSwitchPreparation == nil }
                            XCTAssertNil(vm.providerSwitchPreview)
                            XCTAssertFalse(vm.providerSwitchIsCompletingInBackground(session))
                            XCTAssertEqual(savedTuples.count, prewrite ? 0 : 1)
                            if !prewrite {
                                let saved = try XCTUnwrap(savedTuples.first)
                                XCTAssertEqual(saved.agentKind, AgentProviderKind.cursor.rawValue)
                                XCTAssertEqual(saved.agentModel, model)
                                XCTAssertEqual(saved.acpModelParameterSelections, expected)
                            }
                            let ready = await AgentSessionActor.run {
                                XCTAssertEqual(session.items.count { $0.recoveryDiagnostic?.outcome == "failed" }, prewrite ? 1 : 0)
                                XCTAssertEqual(session.acpModelParameterSelections, prewrite ? [low] : expected)
                                if prewrite {
                                    XCTAssertEqual(session.selectedAgent, sourceAgent)
                                    XCTAssertEqual(session.selectedModelRaw, sourceModel)
                                    XCTAssertEqual(session.pendingHandoff, slot)
                                }
                                session.isInstallingHandoffWorktreeBindings = false
                                return session.pendingHandoff
                            }
                            if !prewrite {
                                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("separate-parameter.json") }
                                vm.selectACPModelParameter(low)
                                try await AsyncTestWait.waitUntil("separate ACP parameter written") {
                                    await AgentSessionActor.run { session.acpModelParameterSelections == [low] }
                                }
                                XCTAssertNil(vm.providerSwitchPreview)
                                await AgentSessionActor.run {
                                    XCTAssertEqual(session.acpModelParameterSelections, [low], "Separate ACP control keeps its existing immediate behavior")
                                    XCTAssertEqual(session.pendingHandoff, ready)
                                }
                            }
                        } catch {
                            await AgentSessionActor.run { session.isInstallingHandoffWorktreeBindings = false }
                            throw error
                        }
                    }
                }
            }
        }

        func testSourceGenerationCompletionNeverRetargetsReboundSession() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-drift.json") }
                vm.test_providerSwitchGeneration = { outgoing, _, _ in
                    outgoing.appendItem(.assistant("late source result", sequenceIndex: outgoing.nextSequenceIndex))
                    outgoing.runState = .completed
                    outgoing.testInstallPersistentSessionBinding(sessionID: UUID())
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                await vm.generateProviderSwitchHandover(preview.id)
                // The synchronous terminal guard must refuse before scheduling a rebuild.
                XCTAssertFalse(vm.providerSwitchPreview?.generationFinished ?? true)
                XCTAssertEqual(vm.providerSwitchPreview?.id, preview.id)
                XCTAssertEqual(vm.providerSwitchPreview?.binding, preview.binding)
                XCTAssertNil(vm.providerSwitchPreview?.choices.first { $0.mode == .summary }?.carrier)
                XCTAssertNotNil(vm.providerSwitchPreviewBlocker(preview))
                await AgentSessionActor.run { XCTAssertNil(session.pendingHandoff.payload) }
            }
        }

        func testSwitchSourceGenerationUsesOrdinaryUnauthoredTurnWithoutConsumingComposer() async throws {
            for tools in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let workflow = await AgentSessionActor.run {
                        session.draftText = "keep composer"
                        session.selectedWorkflow = .init(customID: UUID(), displayName: "Keep workflow")
                        return session.selectedWorkflow
                    }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation.json") }
                    vm.test_providerSwitchGeneration = { outgoing, rowID, request in
                        guard let row = outgoing.items.first(where: { $0.id == rowID }) else { return XCTFail("Generation row missing") }
                        XCTAssertEqual(row.text, request)
                        XCTAssertNil(row.userInputOrigin)
                        XCTAssertNil(row.crossSessionAttribution)
                        if tools { outgoing.appendItem(.init(kind: .toolCall, text: "effect", toolName: "read_file", sequenceIndex: outgoing.nextSequenceIndex)) }
                        outgoing.appendItem(.assistant("source-written summary", sequenceIndex: outgoing.nextSequenceIndex))
                        outgoing.runState = .completed
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    var generationRebuildFinished = false
                    vm.test_providerSwitchGenerationRebuildDidFinish = { generationRebuildFinished = true }
                    defer { vm.test_providerSwitchGenerationRebuildDidFinish = nil }
                    await vm.generateProviderSwitchHandover(id)
                    try await AsyncTestWait.waitUntil("source generation has a measured preview") {
                        generationRebuildFinished && vm.providerSwitchPreview?.id != id && vm.providerSwitchPreview?.building == false
                    }
                    let summary = try XCTUnwrap(vm.providerSwitchPreview?.choices.first { $0.mode == .summary })
                    if tools {
                        XCTAssertEqual(summary.unavailable, "the model used tools")
                        XCTAssertNil(summary.carrier)
                    } else {
                        XCTAssertNil(summary.unavailable)
                        XCTAssertNotNil(summary.carrier)
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.draftText, "keep composer")
                        XCTAssertEqual(session.selectedWorkflow, workflow)
                        XCTAssertNil(session.pendingHandoff.payload, "Generate must never auto-apply")
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" })
                    }
                }
            }
        }

        func testSwitchCutoffUsesCanonicalTailAndSurvivesActualSaveRestore() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let (durableTail, meta) = try await AgentSessionActor.run {
                    let durableTail = try XCTUnwrap(session.items.last?.id)
                    let meta = AgentChatItem(kind: .toolCall, text: "filtered harness status", toolName: "set_status", sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(meta)
                    return (durableTail, meta)
                }
                vm.test_setAgentSessionSaver { saved, workspace, _ in
                    try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                try await AsyncTestWait.waitUntil("canonical cutoff preview settled") { vm.providerSwitchPreview?.building == false }
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(preview.cutoff, durableTail)
                XCTAssertNotEqual(preview.cutoff, meta.id)
                let applied = await vm.applyProviderSwitch(preview.id)
                XCTAssertTrue(applied)
                await AgentSessionActor.run { session.hasLoadedPersistedState = false }
                let restored = await vm.ensureSessionReady(tabID: session.tabID, reconnectActiveProviders: false)
                XCTAssertTrue(restored === session)
                await onSessionActor {
                    XCTAssertFalse(restored.items.contains { $0.id == meta.id })
                    XCTAssertEqual(restored.pendingHandoff.sourceItemID, durableTail)
                    XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(restored))
                    guard case .success(.some) = await vm.test_linkExecution.providerSwitchSendAdmission(session: restored, input: "new ordinary input") else {
                        return XCTFail("A canonical tail must not become stale after normalization and restore")
                    }
                }
            }
        }

        func testReviewNoticeFilteringKeepsEarlierCompactedEventsAndExcludesOwnEmptyHistoryNotice() async throws {
            for empty in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let carrierPayload = try switchCarrier()
                    let cutoff = await AgentSessionActor.run { () -> UUID? in
                        session.setItemsSilently([], reason: .testOverride)
                        session.transcript = .empty
                        session.nextSequenceIndex = 0
                        var cutoff: UUID?
                        if !empty {
                            let olderApplied = AgentTranscriptRecoveryDiagnostic(sequenceIndex: 2, reason: "providerSwitch", outcome: "applied", text: "older completed switch applied")
                            let olderSent = AgentTranscriptRecoveryDiagnostic(sequenceIndex: 3, reason: "providerSwitch", outcome: "sent", text: "older completed switch sent")
                            let anchor = AgentTranscriptRecoveryDiagnostic(sequenceIndex: 10, reason: "resume", outcome: "freshThreadStarted", text: "retained cutoff event")
                            cutoff = anchor.id
                            let request = AgentChatItem.user("compacted original task", sequenceIndex: 0)
                            var turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
                            turn.retentionTier = .condensed
                            turn.summary = .init(requestText: nil, conclusionText: "retained conclusion", compactConclusionText: nil, middleSummaryText: "retained middle", toolCount: 0, notableToolNames: [], keyPaths: [], compactedActivityCount: 0, hadWarning: false, hadError: false, recoveryDiagnostics: [olderApplied, olderSent, anchor])
                            session.transcript = AgentTranscript(turns: [turn])
                        }
                        session.pendingHandoff = .init(payload: carrierPayload, createdAt: Date(), sourceItemID: cutoff, providerSwitchDelivery: .ready)
                        session.nextSequenceIndex = empty ? 0 : 11
                        session.appendItem(.system("own pending switch notice", sequenceIndex: empty ? 0 : 11, recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "applied", text: "own pending switch notice")))
                        return cutoff
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    try await AsyncTestWait.waitUntil("pending notice review settled") { vm.providerSwitchPreview?.building == false }
                    let preview = try XCTUnwrap(vm.providerSwitchPreview)
                    let payload = await vm.providerSwitchPayload(preview.id, mode: .newestTurns)
                    let recent = try XCTUnwrap(payload)
                    XCTAssertFalse(recent.contains("own pending switch notice"))
                    if !empty {
                        XCTAssertTrue(recent.contains("older completed switch applied"))
                        XCTAssertTrue(recent.contains("older completed switch sent"))
                        XCTAssertTrue(recent.contains("retained cutoff event"))
                    }
                    await AgentSessionActor.run { XCTAssertEqual(session.pendingHandoff.sourceItemID, cutoff) }
                }
            }
        }

        func testGeneratedSummaryKeepsReadableHistoryAndRefitsOnlyDraftOrWorkflowChanges() async throws {
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
            for drift in ["input", "reasoning", "claude", "parameters"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let targetAgent: AgentProviderKind = switch drift {
                    case "reasoning": .codexExec
                    case "claude": .claudeCode
                    case "parameters": .cursor
                    default: await AgentSessionActor.run { session.selectedAgent }
                    }
                    let defaultModel = vm.defaultModelRaw(for: targetAgent)
                    let sessionID = await AgentSessionActor.run {
                        session.selectedAgent = targetAgent
                        session.selectedModelRaw = defaultModel
                        return session.activeAgentSessionID
                    }
                    vm.updateBindingsFromSession(session)
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("readable-summary.json") }
                    var generations = 0
                    vm.test_providerSwitchGeneration = { outgoing, _, _ in
                        await MainActor.run { generations += 1 }
                        outgoing.appendItem(.assistant("validated source summary", sequenceIndex: outgoing.nextSequenceIndex))
                        outgoing.runState = .completed
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    await vm.generateProviderSwitchHandover(originalID)
                    try await AsyncTestWait.waitUntil("generated readable summary") { vm.providerSwitchPreview?.generatedSummary != nil && vm.providerSwitchPreview?.building == false }
                    var preview = try XCTUnwrap(vm.providerSwitchPreview)
                    let sourceRevision = preview.sourceRevision
                    let cutoff = preview.cutoff
                    let summary = try XCTUnwrap(preview.choices.first(where: { $0.mode == .summary })?.carrier)
                    XCTAssertEqual(summary.historyReference?.sessionID, sessionID)
                    let rendered = AgentProviderHandover.render(summary)
                    XCTAssertTrue(rendered.contains("availability=\"readable\""))
                    XCTAssertTrue(rendered.contains("validated source summary"))
                    for workflowChange in [false, true] {
                        let oldID = preview.id
                        if workflowChange {
                            vm.selectWorkflow(.init(customID: UUID(), displayName: "New workflow", template: String(repeating: "wrapper ", count: 2000) + "$ARGUMENTS"))
                        } else {
                            vm.storeDraftText(for: session.tabID, String(repeating: "draft ", count: 2000))
                            vm.updateBindingsFromSession(session)
                        }
                        try await AsyncTestWait.waitUntil("composition-only summary refit") { vm.providerSwitchPreview?.id != oldID && vm.providerSwitchPreview?.building == false }
                        let current = try XCTUnwrap(vm.providerSwitchPreview)
                        XCTAssertEqual(current.sourceRevision, sourceRevision)
                        XCTAssertEqual(current.cutoff, cutoff)
                        XCTAssertEqual(current.generatedSummary?.text, "validated source summary")
                        XCTAssertEqual(current.choices.first(where: { $0.mode == .summary })?.carrier?.historyReference?.sessionID, sessionID)
                        XCTAssertNotNil(current.choices.first(where: { $0.mode == .summary })?.carrier)
                        XCTAssertGreaterThan(try XCTUnwrap(current.budget).inputTokens, 2048)
                        XCTAssertEqual(generations, 1, "Refitting must never rerun Generate")
                        preview = current
                    }
                    await AgentSessionActor.run {
                        switch drift {
                        case "reasoning":
                            session.selectedReasoningEffortRaw = session.selectedReasoningEffortRaw == "high" ? "low" : "high"
                        case "claude":
                            session.selectedClaudeEffortRaw = session.selectedClaudeEffortRaw == "high" ? "low" : "high"
                        case "parameters":
                            let selection = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: session.selectedModelRaw, kind: .thinking, configID: "effort", valueRaw: "high")
                            session.recordAcceptedACPModelParameterWrite([selection])
                            session.acpModelParameterSelections = [selection]
                        default:
                            session.appendItem(.user("later accepted source input", sequenceIndex: session.nextSequenceIndex))
                        }
                    }
                    // Exercise the held source configuration written by the existing effort/ACP owners,
                    // not global preference writes or another hand-built expected summary predicate.
                    vm.updateBindingsFromSession(session)
                    try await AsyncTestWait.waitUntil("source \(drift) change invalidates summary") { vm.providerSwitchPreview?.id != preview.id && vm.providerSwitchPreview?.building == false }
                    let invalidated = try XCTUnwrap(vm.providerSwitchPreview)
                    if drift != "input" {
                        XCTAssertEqual(invalidated.sourceRevision, sourceRevision)
                        XCTAssertEqual(invalidated.cutoff, cutoff)
                        XCTAssertEqual(invalidated.sourceAgent, preview.sourceAgent)
                        XCTAssertEqual(invalidated.sourceModel, preview.sourceModel)
                    }
                    XCTAssertNil(invalidated.generatedSummary)
                    XCTAssertNil(invalidated.choices.first(where: { $0.mode == .summary })?.carrier)
                    XCTAssertEqual(generations, 1, "Source configuration drift must not automatically Generate")
                    await AgentSessionActor.run { XCTAssertNil(session.pendingHandoff.payload) }
                }
            }
        }

        func testGeneratedSummarySurvivesOwedNoticeReceiptAndLaterNoticeRefit() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let (endpoint, lane) = try await summaryMonitorContext(fixture)
                @AgentSessionActor
                final class NoticesBox {
                    var notices: AgentSessionLinkPassiveStatusNotices
                    init(endpoint: DomainAgentSessionLinkEndpointIdentity) {
                        notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
                    }
                }
                let finished = AgentSessionLinkPassiveStatusNotices.Sample(reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID, displayName: lane.displayName, status: .idle, idleForSend: true, latestVisibleAssistantPreview: "First lane result")
                let box = await AgentSessionActor.run { () -> NoticesBox in
                    let box = NoticesBox(endpoint: endpoint)
                    box.notices.enable(samples: [lane], linkSetRevision: 1)
                    box.notices.reconcile(samples: [finished], linkSetRevision: 1, deliverable: true)
                    XCTAssertEqual(box.notices.snapshot.entries.count, 1)
                    vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(box.notices.snapshot, to: endpoint)
                    return box
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("owed-summary.json") }
                var generations = 0
                vm.test_providerSwitchGeneration = { [unowned vm] outgoing, _, request in
                    await MainActor.run { generations += 1 }
                    let decorated = vm.test_linkExecution.agentSessionLinkDecoratedProviderText(request, session: outgoing, dispatchID: .claudeNativeSend(UUID()))
                    do {
                        let receipt = try XCTUnwrap(decorated.claim?.passive?.receipt)
                        XCTAssertTrue(decorated.text.contains("First lane result"))
                        vm.test_linkExecution.acceptAgentSessionLinkPromptClaim(decorated.claim)
                        box.notices.apply(receipt)
                        XCTAssertTrue(box.notices.snapshot.entries.isEmpty, "Apply the actually rendered receipt through the existing reducer")
                        vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(box.notices.snapshot, to: endpoint)
                    } catch { XCTFail("Missing ordinary notice claim: \(error)") }
                    outgoing.appendItem(.assistant("summary remains valid after normal notice delivery", sequenceIndex: outgoing.nextSequenceIndex))
                    outgoing.runState = .completed
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let original = try XCTUnwrap(vm.providerSwitchPreview)
                await vm.generateProviderSwitchHandover(original.id)
                try await AsyncTestWait.waitUntil("summary rebuild after receipt") { vm.providerSwitchPreview?.id != original.id && vm.providerSwitchPreview?.building == false }
                let settled = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(settled.generatedSummary?.text, "summary remains valid after normal notice delivery")
                XCTAssertNotNil(settled.choices.first { $0.mode == .summary }?.carrier)
                XCTAssertLessThan(try XCTUnwrap(settled.budget).instructionTokens, try XCTUnwrap(original.budget).instructionTokens)
                await AgentSessionActor.run {
                    box.notices.reconcile(samples: [lane], linkSetRevision: 1, deliverable: true)
                    box.notices.reconcile(samples: [finished], linkSetRevision: 1, deliverable: true)
                    XCTAssertEqual(box.notices.snapshot.entries.count, 1)
                    vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(box.notices.snapshot, to: endpoint)
                }
                vm.updateBindingsFromSession(session)
                try await AsyncTestWait.waitUntil("summary refit for newly owed notice") { vm.providerSwitchPreview?.id != settled.id && vm.providerSwitchPreview?.building == false }
                let current = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(current.generatedSummary?.text, settled.generatedSummary?.text)
                XCTAssertEqual(current.cutoff, settled.cutoff)
                XCTAssertEqual(current.sourceRevision, settled.sourceRevision)
                XCTAssertNotNil(current.choices.first { $0.mode == .summary }?.carrier)
                XCTAssertGreaterThan(try XCTUnwrap(current.budget).instructionTokens, try XCTUnwrap(settled.budget).instructionTokens)
                XCTAssertEqual(generations, 1)
                await AgentSessionActor.run {
                    XCTAssertEqual(box.notices.snapshot.entries.count, 1, "Refitting must not acknowledge newly owed content")
                    XCTAssertNil(session.pendingHandoff.payload)
                }
            }
        }

        func testSameProviderPreviewRetainsOpeningProofOnAugmentationTimeout() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                // The augmentation gate runs only for ACP destinations.
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                let augmentation = SwitchGate()
                let deadline = SwitchGate()
                vm.test_afterProviderInputAugmentation = { await augmentation.wait() }
                vm.test_providerSwitchDeadlineGates[.previewAugmentation] = { await deadline.wait() }
                defer {
                    augmentation.open()
                    deadline.open()
                    vm.test_afterProviderInputAugmentation = nil
                }
                let build = Task { await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID) }
                try await AsyncTestWait.waitUntil("same-provider augmentation suspended") { augmentation.entered }
                let opening = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertTrue(opening.building)
                XCTAssertNotEqual(vm.providerSwitchPreviewBlocker(opening), AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
                deadline.open()
                _ = await build.value
                let expired = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchPreviewBlocker(expired), AgentSessionLinkSendFailure.targetNotIdle.message)
            }
        }

        func testSameProviderPreviewRejectsChangedLinkInstructionsAndMissingProof() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let (agent, model) = await AgentSessionActor.run { (session.selectedAgent, session.selectedModelRaw) }
                await vm.openProviderSwitchPreview(agent: agent, model: model, tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let needsReview = AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
                XCTAssertNotEqual(vm.providerSwitchPreviewBlocker(preview), needsReview)
                let host = vm.runtimeHost
                XCTAssertEqual(host.w25_cachedProviderSwitchTab(for: session.tabID)?.instructionsForPreviewDestination, preview.instructions)

                _ = try await summaryMonitorContext(fixture)
                await host.w25_refreshSnapshotCache(for: session)
                let changed = try XCTUnwrap(host.w25_cachedProviderSwitchTab(for: session.tabID)?.instructionsForPreviewDestination)
                XCTAssertNotEqual(changed, preview.instructions)
                XCTAssertEqual(vm.providerSwitchPreviewBlocker(preview), needsReview)

                vm.cancelProviderSwitchPreview()
                await host.w25_refreshSnapshotCache(for: session)
                let closed = try XCTUnwrap(host.w25_cachedProviderSwitchTab(for: session.tabID))
                XCTAssertNil(closed.instructionsForPreviewDestination)
                XCTAssertTrue(closed.instructionsForCurrentAgent.isEmpty)
                XCTAssertEqual(vm.providerSwitchPreviewBlocker(preview), needsReview)
            }
        }

        func testParkedFrameRemainsInFullPreviewInstructionsButNotSummaryProvenance() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let baseline = try XCTUnwrap(vm.providerSwitchPreview)
                let frame = try await AgentSessionActor.run {
                    var state = AgentSelfCompactState()
                    _ = state.reserve(note: "parked continuation evidence", idempotencyKey: "preview-frame", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes)
                    state.active?.phase = .parked
                    session.selfCompactState = state
                    return try XCTUnwrap(session.selfCompactState.parkedNote?.frame)
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let parked = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertTrue(parked.instructions.contains(frame))
                XCTAssertEqual(parked.instructions.filter { $0 != frame }, baseline.instructions)
                XCTAssertEqual(parked.instructionProvenance, baseline.instructionProvenance)
                XCTAssertFalse(parked.instructionProvenance.contains(frame))
                XCTAssertNotNil(vm.providerSwitchPreviewBlocker(parked), "A parked note still blocks Generate")
            }
        }

        func testGeneratedSummaryDropsOnStableMonitorInstructionChanges() async throws {
            for drift in ["membership", "grant", "reference"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (endpoint, lane) = try await summaryMonitorContext(fixture)
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("stable-instructions.json") }
                    var generations = 0
                    vm.test_providerSwitchGeneration = { outgoing, _, _ in
                        await MainActor.run { generations += 1 }
                        outgoing.appendItem(.assistant("summary for original monitor authority", sequenceIndex: outgoing.nextSequenceIndex))
                        outgoing.runState = .completed
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    await vm.generateProviderSwitchHandover(originalID)
                    try await AsyncTestWait.waitUntil("summary before stable instruction change") { vm.providerSwitchPreview?.id != originalID && vm.providerSwitchPreview?.building == false }
                    let settled = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertNotNil(settled.generatedSummary)
                    await AgentSessionActor.run {
                        vm.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                            observerSessionID: endpoint.sessionID, linkSetRevision: 2,
                            items: drift == "membership" ? [] : [.init(targetSessionID: lane.targetSessionID, displayName: lane.displayName, capabilityNames: drift == "grant" ? ["poll"] : ["poll", "read"], reference: drift == "reference" ? .init(linkID: lane.reference.linkID, generation: lane.reference.generation + 1) : lane.reference)]
                        ), to: endpoint)
                    }
                    vm.updateBindingsFromSession(session)
                    try await AsyncTestWait.waitUntil("summary invalidated by stable \(drift)") { vm.providerSwitchPreview?.id != settled.id && vm.providerSwitchPreview?.building == false }
                    let current = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertNotEqual(current.instructions, settled.instructions)
                    XCTAssertEqual(current.sourceRevision, settled.sourceRevision)
                    XCTAssertEqual(current.cutoff, settled.cutoff)
                    XCTAssertNil(current.generatedSummary, drift)
                    XCTAssertNil(current.choices.first { $0.mode == .summary }?.carrier, drift)
                    XCTAssertEqual(generations, 1)
                    await AgentSessionActor.run {
                        XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text == "summary for original monitor authority" })
                    }
                }
            }
        }

        func testGeneratedSummaryRefitBudgetsFullOwedInstructionsAndWithholdsOversizedCarrier() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let (endpoint, lane) = try await summaryMonitorContext(fixture)
                var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
                notices.enable(samples: [lane], linkSetRevision: 1)
                let initialSnapshot = notices.snapshot
                await AgentSessionActor.run {
                    vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(initialSnapshot, to: endpoint)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("summary-full-budget.json") }
                var generations = 0
                vm.test_providerSwitchGeneration = { outgoing, _, _ in
                    await MainActor.run { generations += 1 }
                    outgoing.appendItem(.assistant("bounded summary", sequenceIndex: outgoing.nextSequenceIndex))
                    outgoing.runState = .completed
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                await vm.generateProviderSwitchHandover(originalID)
                try await AsyncTestWait.waitUntil("summary before full instruction boundary") { vm.providerSwitchPreview?.id != originalID && vm.providerSwitchPreview?.building == false }
                let settled = try XCTUnwrap(vm.providerSwitchPreview)
                let carrier = try XCTUnwrap(settled.choices.first { $0.mode == .summary }?.carrier)
                let budget = try XCTUnwrap(settled.budget)
                let inputAllowance = budget.inputTokens + budget.remainingCarrierTokens - AgentProviderHandover.estimate(AgentProviderHandover.render(carrier)) - 32
                vm.storeDraftText(for: session.tabID, String(repeating: "d", count: Int(inputAllowance / AgentProviderHandover.estimate("d"))))
                vm.updateBindingsFromSession(session)
                try await AsyncTestWait.waitUntil("summary near capacity without notice") { vm.providerSwitchPreview?.id != settled.id && vm.providerSwitchPreview?.building == false }
                let fitting = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertNotNil(fitting.choices.first { $0.mode == .summary }?.carrier)
                XCTAssertTrue(try XCTUnwrap(fitting.budget).fits(carrier))
                let finished = AgentSessionLinkPassiveStatusNotices.Sample(reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID, displayName: lane.displayName, status: .idle, idleForSend: true, latestVisibleAssistantPreview: String(repeating: "N", count: 280))
                notices.reconcile(samples: [finished], linkSetRevision: 1, deliverable: true)
                XCTAssertEqual(notices.snapshot.entries.count, 1)
                let updatedSnapshot = notices.snapshot
                await AgentSessionActor.run {
                    vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(updatedSnapshot, to: endpoint)
                }
                vm.updateBindingsFromSession(session)
                try await AsyncTestWait.waitUntil("summary exceeds full current instruction budget") { vm.providerSwitchPreview?.id != fitting.id && vm.providerSwitchPreview?.building == false }
                let current = try XCTUnwrap(vm.providerSwitchPreview)
                let currentBudget = try XCTUnwrap(current.budget)
                XCTAssertGreaterThan(currentBudget.instructionTokens, try XCTUnwrap(fitting.budget).instructionTokens)
                XCTAssertFalse(currentBudget.fits(carrier))
                XCTAssertEqual(current.generatedSummary?.text, "bounded summary", "Keep existing internal retention semantics")
                XCTAssertNil(current.choices.first { $0.mode == .summary }?.carrier)
                XCTAssertEqual(current.choices.first { $0.mode == .summary }?.unavailable, "the summary is too large")
                vm.providerSwitchPreview?.selected = .summary
                let applied = await vm.applyProviderSwitch(current.id)
                XCTAssertFalse(applied)
                XCTAssertEqual(generations, 1)
                await AgentSessionActor.run {
                    XCTAssertNil(session.pendingHandoff.payload, "No overbudget carrier may become sendable")
                    XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text == "bounded summary" })
                }
            }
        }

        func testGenerationSettlementInvalidatesSourceConfigurationDriftWithoutAutomaticRetry() async throws {
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
            for timing in ["during", "queued"] {
                for drift in ["none", "reasoning", "claude", "parameters"] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        let targetAgent: AgentProviderKind = switch drift {
                        case "reasoning": .codexExec
                        case "claude": .claudeCode
                        case "parameters": .cursor
                        default: await AgentSessionActor.run { session.selectedAgent }
                        }
                        let defaultModel = vm.defaultModelRaw(for: targetAgent)
                        let (binding, agent, model) = await AgentSessionActor.run {
                            session.selectedAgent = targetAgent
                            session.selectedModelRaw = defaultModel
                            return (session.currentRestorationBindingToken, session.selectedAgent, session.selectedModelRaw)
                        }
                        vm.updateBindingsFromSession(session)
                        vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("settlement-config.json") }
                        var generations = 0
                        var conclusionID: UUID?
                        var settledRevision: Int?
                        vm.test_providerSwitchGeneration = { outgoing, _, _ in
                            let conclusion = AgentChatItem.assistant("result for the captured source configuration", sequenceIndex: outgoing.nextSequenceIndex)
                            outgoing.appendItem(conclusion)
                            outgoing.runState = .completed
                            if timing == "queued" {
                                // Queue the real settlement task, then change only configuration in
                                // this uninterrupted actor turn, before its replacement preview opens.
                                await MainActor.run { vm.providerSwitchGenerationSettled(outgoing) }
                            }
                            let revision = outgoing.sourceItemsRevision
                            switch drift {
                            case "reasoning":
                                outgoing.selectedReasoningEffortRaw = outgoing.selectedReasoningEffortRaw == "high" ? "low" : "high"
                            case "claude":
                                outgoing.selectedClaudeEffortRaw = outgoing.selectedClaudeEffortRaw == "high" ? "low" : "high"
                            case "parameters":
                                let selection = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: outgoing.selectedModelRaw, kind: .thinking, configID: "effort", valueRaw: "high")
                                outgoing.recordAcceptedACPModelParameterWrite([selection])
                                outgoing.acpModelParameterSelections = [selection]
                            default: break
                            }
                            XCTAssertEqual(outgoing.sourceItemsRevision, revision, "Configuration drift must not be disguised as transcript drift")
                            await MainActor.run {
                                generations += 1
                                conclusionID = conclusion.id
                                settledRevision = revision
                                vm.updateBindingsFromSession(outgoing)
                            }
                        }
                        await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                        let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                        await vm.generateProviderSwitchHandover(originalID)
                        try await AsyncTestWait.waitUntil("settlement rebuild after \(timing) \(drift) drift") {
                            vm.providerSwitchPreview?.id != originalID && vm.providerSwitchPreview?.building == false
                        }
                        let current = try XCTUnwrap(vm.providerSwitchPreview)
                        XCTAssertEqual(current.binding, binding)
                        XCTAssertEqual(current.sourceAgent, agent)
                        XCTAssertEqual(current.sourceModel, model)
                        XCTAssertEqual(current.sourceRevision, settledRevision)
                        XCTAssertEqual(current.cutoff, conclusionID)
                        XCTAssertNil(current.generationItemID, "Invalidation must not leave Generating stuck")
                        XCTAssertNotNil(current.wordLimit)
                        XCTAssertNil(vm.providerSwitchPreviewBlocker(current), "The next explicit Generate must remain available")
                        if drift == "none" {
                            XCTAssertEqual(current.generatedSummary?.text, "result for the captured source configuration")
                            XCTAssertNotNil(current.choices.first(where: { $0.mode == .summary })?.carrier)
                        } else {
                            XCTAssertNil(current.generatedSummary, "\(timing) \(drift)")
                            XCTAssertNil(current.choices.first(where: { $0.mode == .summary })?.carrier, "\(timing) \(drift)")
                        }
                        XCTAssertEqual(generations, 1, "Invalidation never automatically Generates")
                        let expectedConclusionID = conclusionID
                        await AgentSessionActor.run {
                            XCTAssertTrue(session.items.contains { $0.id == expectedConclusionID }, "The invalidated result remains ordinary retained history")
                            XCTAssertNil(session.pendingHandoff.payload)
                            XCTAssertNil(session.activeComposerSubmitAttempt)
                        }
                    }
                }
            }
        }

        func testGenerationSettlementRefitsOnlyDraftWorkflowAndRejectsInstructionOrCompositionDrift() async throws {
            for timing in ["during", "queued"] {
                for drift in ["draft", "workflow", "interview", "instructions"] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        // Generate itself supplies this chat's first assistant. Its derived Interview
                        // eligibility changes normally; the independent preference must stay fenced.
                        await AgentSessionActor.run {
                            session.setItemsSilently([.user("Source task", sequenceIndex: 0)], reason: .testOverride)
                            session.transcript = .empty
                            session.nextSequenceIndex = 1
                        }
                        vm.interviewFirst = true
                        vm.updateBindingsFromSession(session)
                        vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("settlement-composition.json") }
                        let instructionEndpoint: DomainAgentSessionLinkEndpointIdentity? = if drift == "instructions" {
                            try await summaryMonitorContext(fixture).0
                        } else {
                            nil
                        }
                        var generations = 0
                        var conclusionID: UUID?
                        vm.test_providerSwitchGeneration = { [unowned vm] outgoing, _, _ in
                            let conclusion = AgentChatItem.assistant("summary under original instructions", sequenceIndex: outgoing.nextSequenceIndex)
                            outgoing.appendItem(conclusion)
                            outgoing.runState = .completed
                            let revision = outgoing.sourceItemsRevision
                            if drift == "instructions" {
                                if timing == "queued" { await MainActor.run { vm.providerSwitchGenerationSettled(outgoing) } }
                                guard let instructionEndpoint else { return XCTFail("Missing stable membership endpoint") }
                                vm.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(observerSessionID: instructionEndpoint.sessionID, linkSetRevision: 2, items: []), to: instructionEndpoint)
                                XCTAssertEqual(outgoing.sourceItemsRevision, revision)
                                await MainActor.run {
                                    generations += 1
                                    conclusionID = conclusion.id
                                    vm.updateBindingsFromSession(outgoing)
                                }
                            } else {
                                await MainActor.run {
                                    generations += 1
                                    conclusionID = conclusion.id
                                    if timing == "queued" { vm.providerSwitchGenerationSettled(outgoing) }
                                    switch drift {
                                    case "draft":
                                        vm.storeDraftText(for: outgoing.tabID, String(repeating: "draft ", count: 2000))
                                    case "workflow":
                                        vm.selectWorkflow(.init(customID: UUID(), displayName: "New workflow", template: String(repeating: "wrapper ", count: 2000) + "$ARGUMENTS"))
                                    case "interview":
                                        vm.interviewFirst = false
                                    default:
                                        XCTFail("Unexpected drift case: \(drift)")
                                    }
                                    vm.updateBindingsFromSession(outgoing)
                                }
                                XCTAssertEqual(outgoing.sourceItemsRevision, revision)
                            }
                        }
                        await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                        let original = try XCTUnwrap(vm.providerSwitchPreview)
                        XCTAssertTrue(original.composition.includesInterview)
                        await vm.generateProviderSwitchHandover(original.id)
                        try await AsyncTestWait.waitUntil("settlement after \(timing) \(drift)") {
                            vm.providerSwitchPreview?.id != original.id && vm.providerSwitchPreview?.building == false
                        }
                        let current = try XCTUnwrap(vm.providerSwitchPreview)
                        XCTAssertFalse(current.composition.includesInterview)
                        XCTAssertNil(current.generationItemID)
                        XCTAssertEqual(current.cutoff, conclusionID)
                        if drift == "draft" || drift == "workflow" {
                            XCTAssertEqual(current.generatedSummary?.text, "summary under original instructions", "\(timing) \(drift)")
                            let carrier = try XCTUnwrap(current.choices.first { $0.mode == .summary }?.carrier)
                            let budget = try XCTUnwrap(current.budget)
                            XCTAssertGreaterThan(budget.inputTokens, 2048)
                            XCTAssertTrue(budget.fits(carrier), "Allowed refits still measure the current composed input")
                        } else {
                            if drift == "instructions" { XCTAssertNotEqual(current.instructions, original.instructions) }
                            XCTAssertNil(current.generatedSummary, "\(timing) \(drift)")
                            XCTAssertNil(current.choices.first { $0.mode == .summary }?.carrier, "\(timing) \(drift)")
                        }
                        XCTAssertEqual(generations, 1)
                        let expectedConclusionID = conclusionID
                        await AgentSessionActor.run {
                            XCTAssertTrue(session.items.contains { $0.id == expectedConclusionID })
                            XCTAssertNil(session.pendingHandoff.payload)
                            XCTAssertNil(session.activeComposerSubmitAttempt)
                        }
                    }
                }
            }
        }

        private func waitForOwnerValidatedSessionList(_ vm: AgentModeViewModel) async throws {
            // Discard checks ownership against sidebar readiness. The refresh can finish
            // before the selected chat releases the assembled index to window readers.
            await vm.test_waitForSessionListCacheRefresh()
            try await AsyncTestWait.waitUntil("the source window publishes its session list") {
                vm.test_ownerValidatedSessionListCacheReady
            }
        }

        func testMalformedSwitchCarrierStillPermitsDirectClaimedDiscardWithoutSourceOrReset() async throws {
            for malformed in [
                "<repoprompt_provider_handover version=\"1\" mode=\"history\" source_provider=\" \" source_model=\"model\"></repoprompt_provider_handover>",
                "<repoprompt_provider_handover version=\"1\" mode=\"history\" source_provider=\"source\" source_model=\"model\"><omitted kind=\"older_turns\" first=\"0\" last=\"\(Int.max)\" /></repoprompt_provider_handover>"
            ] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let rows = await AgentSessionActor.run {
                        session.providerSessionID = "native-context-must-survive-discard"
                        session.pendingHandoff = .init(payload: malformed, createdAt: Date(), sourceItemID: session.items.last?.id, providerSwitchDelivery: .sending)
                        return session.items.map(\.id)
                    }
                    var retirements = 0
                    var saves: [AgentSession] = []
                    vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                    let saveURL = fixture.rootURL.appendingPathComponent("discard-corrupt.json")
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        saves.append(saved)
                        return saveURL
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                    let review = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertNil(review.source, "Corrupt source XML must never acquire the selected provider as its author")
                    XCTAssertEqual(vm.providerSwitchPreviewBlocker(review), AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
                    let switched = await vm.applyProviderSwitch(review.id)
                    XCTAssertFalse(switched)
                    vm.cancelProviderSwitchPreview()
                    let probe = try XCTUnwrap(vm.providerSwitchExactOwnerProbe)
                    let ownsSession = await probe(session)
                    XCTAssertTrue(ownsSession, "Discard requires the fixture to own the restored chat")
                    let discarded = await vm.discardProviderSwitchHandover(tabID: session.tabID)
                    XCTAssertTrue(discarded)
                    XCTAssertNil(vm.providerSwitchPreview, "Banner Discard must not publish or render a Review")
                    XCTAssertEqual(retirements, 0)
                    // Check the claimed discard here. A later window-close save can outlive this test.
                    XCTAssertEqual(saves.count, 1)
                    for saved in saves {
                        XCTAssertEqual(saved.composeTabID, session.tabID)
                        XCTAssertNil(saved.pendingHandoffPayload)
                        XCTAssertNil(saved.pendingHandoffProviderSwitchDelivery)
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.pendingHandoff, .init())
                        XCTAssertEqual(session.providerSessionID, "native-context-must-survive-discard")
                        XCTAssertEqual(Array(session.items.dropLast()).map(\.id), rows)
                        XCTAssertEqual(session.items.last?.text, "Pending handover discarded; chat history unchanged.")
                        XCTAssertEqual(session.items.last?.recoveryDiagnostic?.outcome, "discarded")
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testDirectBannerDiscardPresentsOwnedSaveFailuresWithoutChangingRecoveryPolicy() async throws {
            enum Fault: Error { case write }
            for phase in ["prewrite", "indeterminate"] {
                for drift in ["none", "binding", "slot"] where phase == "indeterminate" || drift == "none" {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        try await installSwitch(fixture)
                        let (originalHandoff, originalRows, sessionID) = await AgentSessionActor.run {
                            session.providerSessionID = "discard-must-not-retire-native-context"
                            return (session.pendingHandoff, session.items.map(\.id), session.activeAgentSessionID)
                        }
                        var isDiscardAttemptUnderTest = true
                        var writes = 0
                        var retirements = 0
                        var successorSlot: AgentModeViewModel.PendingHandoffState?
                        vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                        vm.test_providerSwitchBeforeSave = { outgoing in
                            if phase == "prewrite" { outgoing.isInstallingHandoffWorktreeBindings = true }
                        }
                        do {
                            vm.test_setAgentSessionSaver { saved, _, _ in
                                // Window teardown may save again after this operation has settled.
                                // Only the exact Discard under test owns this fault injection.
                                guard isDiscardAttemptUnderTest, saved.id == sessionID else {
                                    return fixture.rootURL.appendingPathComponent("outside-discard-attempt.json")
                                }
                                writes += 1
                                XCTAssertNil(saved.pendingHandoffPayload)
                                XCTAssertNil(saved.pendingHandoffProviderSwitchDelivery)
                                try JSONEncoder().encode(saved).write(to: fixture.rootURL.appendingPathComponent("discard-may-have-written.json"), options: .atomic)
                                if drift == "binding" {
                                    await AgentSessionActor.run { session.testInstallPersistentSessionBinding(sessionID: UUID()) }
                                }
                                if drift == "slot" {
                                    let carrier = try self.switchCarrier(padding: 1)
                                    let replacement = await AgentSessionActor.run {
                                        let replacement = AgentModeViewModel.PendingHandoffState(payload: carrier, createdAt: Date(), sourceItemID: session.items.last?.id, providerSwitchDelivery: .sending)
                                        session.pendingHandoff = replacement
                                        return replacement
                                    }
                                    successorSlot = replacement
                                }
                                throw Fault.write
                            }
                            let action = try XCTUnwrap(vm.requestProviderSwitchBannerAction(for: session, discard: true))
                            let discarded = await action.value
                            isDiscardAttemptUnderTest = false
                            XCTAssertFalse(discarded)
                            XCTAssertNil(vm.providerSwitchPreview, "Failure reporting cannot open Review")
                            XCTAssertNil(vm.providerSwitchMutation)
                            XCTAssertEqual(retirements, 0)
                            XCTAssertEqual(writes, phase == "prewrite" ? 0 : 1)
                            let capturedSuccessorSlot = successorSlot
                            let errorID = await onSessionActor { () -> UUID? in
                                XCTAssertNil(session.activeComposerSubmitAttempt)
                                XCTAssertEqual(session.providerSessionID, "discard-must-not-retire-native-context")
                                XCTAssertEqual(Array(session.items.prefix(originalRows.count)).map(\.id), originalRows)
                                if phase == "prewrite" {
                                    XCTAssertEqual(session.pendingHandoff, originalHandoff)
                                    XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "discarded" })
                                } else if let capturedSuccessorSlot {
                                    XCTAssertEqual(session.pendingHandoff, capturedSuccessorSlot, "A failed older Discard cannot mutate the replacement slot")
                                } else {
                                    XCTAssertEqual(session.pendingHandoff, .init(), "Possible-write failure must not roll the discard back")
                                    XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.outcome == "discarded" }), 1)
                                }
                                if drift == "none" {
                                    let errors = session.items.filter { $0.kind == .error }
                                    XCTAssertEqual(errors.count, 1, "The real banner entry must not silently drop the existing save failure")
                                    if let error = errors.last {
                                        XCTAssertEqual(error.text, phase == "prewrite" ? "Handoff is still preparing this chat's worktree execution location." : String(describing: Fault.write))
                                        // The app publishes new rows when its own background rebuild finishes.
                                        while let refresh = session.derivedTranscriptRefreshTask {
                                            await refresh.value
                                        }
                                        return error.id
                                    }
                                } else {
                                    XCTAssertFalse(session.items.contains { $0.kind == .error }, "A stale Discard failure must not be presented on a successor binding or slot")
                                }
                                return nil
                            }
                            if let errorID {
                                try await AsyncTestWait.waitUntil("captured-session error row published") {
                                    vm.transcriptItems.contains { $0.id == errorID }
                                }
                                XCTAssertTrue(vm.transcriptItems.contains { $0.id == errorID }, "The existing captured-session error row must be visibly published")
                            }
                            await AgentSessionActor.run { session.isInstallingHandoffWorktreeBindings = false }
                            vm.test_providerSwitchBeforeSave = nil
                        } catch {
                            isDiscardAttemptUnderTest = false
                            await AgentSessionActor.run { session.isInstallingHandoffWorktreeBindings = false }
                            vm.test_providerSwitchBeforeSave = nil
                            throw error
                        }
                    }
                }
            }
        }

        func testDeferredBannerActionsRejectChangedObjectBindingWorkspaceOrSlot() async throws {
            for discard in [false, true] {
                for drift in ["unchanged", "binding", "workspace", "slot", "object"] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        try await installSwitch(fixture)
                        let clickedSlot = await AgentSessionActor.run {
                            session.providerSessionID = "clicked-native-context"
                            return session.pendingHandoff
                        }
                        let manager = vm.workspaceManager
                        defer { vm.workspaceManager = manager }
                        var saves = 0
                        var retirements = 0
                        vm.test_setAgentSessionSaver { _, _, _ in
                            saves += 1
                            return fixture.rootURL.appendingPathComponent("banner-discard.json")
                        }
                        vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                        let replacementCarrier = (drift == "slot" || drift == "binding") ? try switchCarrier(padding: 1) : nil
                        let bannerGate = TestReleaseFence(name: "deferred provider switch banner")
                        vm.test_beforeProviderSwitchBannerAction = {
                            await bannerGate.enterAndWait()
                        }
                        defer {
                            bannerGate.release()
                            vm.test_beforeProviderSwitchBannerAction = nil
                        }
                        // This is the synchronous button entry. Hold its task at entry until the
                        // fixture finishes mutating the clicked identity or pending slot off-main.
                        let action = try XCTUnwrap(vm.requestProviderSwitchBannerAction(for: session, discard: discard))
                        let live: AgentTabSession
                        if drift == "object" {
                            live = await AgentSessionActor.run {
                                let replacement = AgentTabSession(tabID: session.tabID)
                                replacement.testInstallPersistentSessionBinding(sessionID: UUID())
                                replacement.pendingHandoff = clickedSlot
                                return replacement
                            }
                            await vm.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: live)
                        } else {
                            live = session
                            if drift == "workspace" { vm.workspaceManager = nil }
                            await AgentSessionActor.run {
                                if drift == "binding" { session.testInstallPersistentSessionBinding(sessionID: UUID()) }
                                if let replacementCarrier {
                                    session.pendingHandoff = .init(payload: replacementCarrier, createdAt: Date(), sourceItemID: session.items.last?.id, providerSwitchDelivery: .sending)
                                }
                            }
                        }
                        bannerGate.release()
                        let (sourceSlot, liveSlot, sourceRows, liveRows) = await AgentSessionActor.run {
                            (session.pendingHandoff, live.pendingHandoff, session.items.map(\.id), live.items.map(\.id))
                        }
                        let applied = await action.value
                        XCTAssertEqual(retirements, 0, "Banner actions never retire a provider")
                        if drift == "unchanged" {
                            XCTAssertTrue(applied)
                            if discard {
                                XCTAssertEqual(saves, 1)
                                XCTAssertNil(vm.providerSwitchPreview, "Direct banner Discard never publishes Review")
                                await AgentSessionActor.run {
                                    XCTAssertEqual(session.providerSessionID, "clicked-native-context")
                                    XCTAssertEqual(session.pendingHandoff, .init())
                                    XCTAssertEqual(Array(session.items.dropLast()).map(\.id), sourceRows)
                                    XCTAssertEqual(session.items.last?.text, "Pending handover discarded; chat history unchanged.")
                                    XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.outcome == "discarded" }), 1)
                                }
                            } else {
                                XCTAssertEqual(saves, 0)
                                let preview = vm.providerSwitchPreview
                                let matches = await AgentSessionActor.run { preview?.matches(session) == true }
                                XCTAssertTrue(matches)
                                XCTAssertEqual(vm.providerSwitchPreview?.originalHandoff, clickedSlot)
                                vm.cancelProviderSwitchPreview()
                                await AgentSessionActor.run {
                                    XCTAssertEqual(session.providerSessionID, "clicked-native-context")
                                    XCTAssertEqual(session.pendingHandoff, clickedSlot)
                                    XCTAssertEqual(session.items.map(\.id), sourceRows)
                                }
                            }
                        } else {
                            XCTAssertFalse(applied, "The deferred \(discard ? "Discard" : "Review") must reject \(drift) drift")
                            XCTAssertEqual(saves, 0)
                            XCTAssertNil(vm.providerSwitchPreview)
                            await AgentSessionActor.run {
                                XCTAssertEqual(session.providerSessionID, "clicked-native-context")
                                XCTAssertEqual(session.pendingHandoff, sourceSlot)
                                XCTAssertEqual(live.pendingHandoff, liveSlot)
                                XCTAssertEqual(session.items.map(\.id), sourceRows)
                                XCTAssertEqual(live.items.map(\.id), liveRows)
                                XCTAssertFalse(live.items.contains { $0.recoveryDiagnostic?.outcome == "discarded" })
                            }
                        }
                        await AgentSessionActor.run {
                            XCTAssertNil(session.activeComposerSubmitAttempt)
                            XCTAssertNil(live.activeComposerSubmitAttempt)
                        }
                    }
                }
            }
        }

        func testGenerationStartupFailureCannotMutateReplacementBuildingPreview() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-startup.json") }
                let (startEntered, startRelease, buildEntered, buildRelease) = await AgentSessionActor.run {
                    (
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>()
                    )
                }
                do {
                    vm.test_providerSwitchGenerationStart = { _, _, _ in
                        startEntered.finish(())
                        await startRelease.value() // Default recorder outcome is the real failed-start branch.
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "first", tabID: session.tabID)
                    let first = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let generation = Task { await vm.generateProviderSwitchHandover(first) }
                    await startEntered.value()
                    vm.cancelProviderSwitchPreview()
                    vm.test_afterProviderInputAugmentation = {
                        await buildEntered.finish(())
                        await buildRelease.value()
                    }
                    let replacement = Task { await vm.openProviderSwitchPreview(agent: .openCode, model: "replacement", tabID: session.tabID) }
                    await buildEntered.value()
                    let replacementID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    XCTAssertTrue(vm.providerSwitchPreview?.choices.isEmpty == true)
                    await AgentSessionActor.run { startRelease.finish(()) }
                    await generation.value
                    XCTAssertEqual(vm.providerSwitchPreview?.id, replacementID)
                    XCTAssertTrue(vm.providerSwitchPreview?.choices.isEmpty == true)
                    XCTAssertNil(vm.providerSwitchPreview?.failure)
                    XCTAssertNil(vm.providerSwitchPreview?.generationItemID)
                    await AgentSessionActor.run { buildRelease.finish(()) }
                    _ = await replacement.value
                    vm.test_providerSwitchGenerationStart = nil
                    vm.test_afterProviderInputAugmentation = nil
                } catch {
                    await AgentSessionActor.run {
                        startRelease.finish(())
                        buildRelease.finish(())
                    }
                    vm.test_providerSwitchGenerationStart = nil
                    vm.test_afterProviderInputAugmentation = nil
                    throw error
                }
            }
        }

        func testGenerationSettlementCannotWriteIntoNewerCompletedPreview() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-settlement.json") }
                vm.test_providerSwitchGeneration = { outgoing, _, _ in
                    outgoing.appendItem(.assistant("old generated summary", sequenceIndex: outgoing.nextSequenceIndex))
                    outgoing.runState = .completed
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "first", tabID: session.tabID)
                let first = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let (rebuildEntered, rebuildRelease, rebuildFinished) = await AgentSessionActor.run {
                    (
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>(),
                        AgentSessionLinkStopSignal<Void>()
                    )
                }
                do {
                    vm.test_providerSwitchGenerationRebuildDidFinish = {
                        Task { @AgentSessionActor in rebuildFinished.finish(()) }
                    }
                    vm.test_afterProviderInputAugmentation = {
                        await rebuildEntered.finish(())
                        await rebuildRelease.value()
                    }
                    await vm.generateProviderSwitchHandover(first)
                    await rebuildEntered.value()
                    vm.cancelProviderSwitchPreview()
                    vm.test_afterProviderInputAugmentation = nil
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "newer", tabID: session.tabID)
                    let newer = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertFalse(newer.building)
                    await AgentSessionActor.run { rebuildRelease.finish(()) }
                    await rebuildFinished.value()
                    XCTAssertEqual(vm.providerSwitchPreview?.id, newer.id)
                    XCTAssertEqual(vm.providerSwitchPreview?.selected, newer.selected)
                    XCTAssertNil(vm.providerSwitchPreview?.generatedSummary)
                    XCTAssertNil(vm.providerSwitchPreview?.choices.first(where: { $0.mode == .summary })?.carrier)
                    await AgentSessionActor.run { XCTAssertNil(session.pendingHandoff.payload) }
                    vm.test_afterProviderInputAugmentation = nil
                    vm.test_providerSwitchGenerationRebuildDidFinish = nil
                } catch {
                    await AgentSessionActor.run { rebuildRelease.finish(()) }
                    vm.test_afterProviderInputAugmentation = nil
                    vm.test_providerSwitchGenerationRebuildDidFinish = nil
                    throw error
                }
            }
        }

        func testProviderSwitchSummarySourceModelDriftUnsticksGeneratingPreview() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-model-drift.json") }
                vm.test_providerSwitchGeneration = { outgoing, _, _ in
                    outgoing.selectedModelRaw = "drifted-source-model"
                    outgoing.appendItem(.assistant("drifted model summary", sequenceIndex: outgoing.nextSequenceIndex))
                    outgoing.runState = .completed
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                await vm.generateProviderSwitchHandover(originalID)
                try await AsyncTestWait.waitUntil("source-model drift refreshes preview instead of sticking on Generating") {
                    vm.providerSwitchPreview?.id != originalID && vm.providerSwitchPreview?.building == false
                }
                let refreshed = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertNil(refreshed.generationItemID, "Source-model drift must clear Generating")
                XCTAssertNil(refreshed.generatedSummary, "Drifted summary must not populate the refreshed preview")
                await AgentSessionActor.run {
                    XCTAssertNil(vm.test_handoff.providerSwitchSummary(for: session), "Stale in-flight summary must be pruned on settlement")
                }
            }
        }

        func testProviderSwitchPreviewReopenedDuringInFlightGenerationReceivesSettlement() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-reopen.json") }
                let (genEntered, genRelease) = await AgentSessionActor.run {
                    (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_providerSwitchGeneration = { outgoing, _, _ in
                        genEntered.finish(())
                        await genRelease.value()
                        outgoing.appendItem(.assistant("summary for reopened preview", sequenceIndex: outgoing.nextSequenceIndex))
                        outgoing.runState = .completed
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let generation = Task { await vm.generateProviderSwitchHandover(originalID) }
                    await genEntered.value()

                    // Dismiss and reopen for the same destination while generation is still in flight.
                    vm.cancelProviderSwitchPreview()
                    XCTAssertNil(vm.providerSwitchPreview)
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let reopened = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertFalse(reopened.building)
                    XCTAssertNotNil(reopened.generationItemID, "Reopened preview must hydrate in-flight generationItemID")

                    await AgentSessionActor.run { genRelease.finish(()) }
                    await generation.value
                    try await AsyncTestWait.waitUntil("reopened preview receives settlement for in-flight generation") {
                        vm.providerSwitchPreview?.id != reopened.id
                            && vm.providerSwitchPreview?.building == false
                            && vm.providerSwitchPreview?.generationItemID == nil
                    }
                    XCTAssertEqual(vm.providerSwitchPreview?.generatedSummary?.text, "summary for reopened preview")
                    vm.test_providerSwitchGeneration = nil
                } catch {
                    await AgentSessionActor.run { genRelease.finish(()) }
                    vm.test_providerSwitchGeneration = nil
                    throw error
                }
            }
        }

        func testReopenedProviderSwitchPreviewClearsDriftedStartupFailure() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let sourceModel = await AgentSessionActor.run { session.selectedModelRaw }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("generation-reopen-startup.json") }
                let (startEntered, startRelease) = await AgentSessionActor.run {
                    (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_providerSwitchGenerationStart = { _, _, _ in
                        startEntered.finish(())
                        await startRelease.value()
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let originalID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    let generation = Task { await vm.generateProviderSwitchHandover(originalID) }
                    await startEntered.value()

                    vm.cancelProviderSwitchPreview()
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let reopened = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertNotNil(reopened.generationItemID)

                    await AgentSessionActor.run {
                        session.selectedModelRaw = "drifted-source-model"
                        startRelease.finish(())
                    }
                    await generation.value
                    try await AsyncTestWait.waitUntil("startup failure refreshes the reopened preview after source drift") {
                        vm.providerSwitchPreview?.id != reopened.id && vm.providerSwitchPreview?.building == false
                    }
                    XCTAssertNil(vm.providerSwitchPreview?.generationItemID)
                    XCTAssertNil(vm.providerSwitchPreview?.generatedSummary)
                    await AgentSessionActor.run {
                        session.selectedModelRaw = sourceModel
                        XCTAssertNil(vm.test_handoff.providerSwitchSummary(for: session))
                    }
                    vm.test_providerSwitchGenerationStart = nil
                } catch {
                    await AgentSessionActor.run { startRelease.finish(()) }
                    vm.test_providerSwitchGenerationStart = nil
                    throw error
                }
            }
        }

        func testCompositionDriftAfterAdmissionRefusesAtPhysicalFence() async throws {
            for drift in ["unchanged", "computerUse", "taskRole"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.selectedModelRaw = "unknown-window"
                    }
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("physical-policy.json") }
                    try await onSessionActor {
                        let prepared = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                        XCTAssertNotNil(prepared)
                        session.installRunID(UUID())
                        session.beginRunAttempt(source: "test.switch.compositionFence")
                        if drift == "computerUse" { session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date()) }
                        if drift == "taskRole" {
                            let id = try XCTUnwrap(session.activeAgentSessionID)
                            let registration = await AgentRunSessionStore.register(sessionID: id)
                            session.mcpControlContext = try .init(sessionID: id, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration, currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: .explore, autoEditOverride: nil)
                            XCTAssertNotEqual(vm.test_linkExecution.providerSwitchInstructionStrings(session, includeSupplement: false), preparation.instructions)
                            XCTAssertTrue(AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(toolName: "history", taskLabelKind: session.mcpControlContext?.taskLabelKind), "This role change affects composition, not history availability")
                        }
                        XCTAssertEqual(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .codexNativeSend(UUID())), drift == "unchanged")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "sent" })
                        if drift != "unchanged" { XCTAssertNil(session.pendingHandoff.providerSwitchDispatch?.dispatchID) }
                    }
                }
            }
        }

        func testOwnedSwitchCarryingAttemptIsBusyUntilTerminalSettlementThenOrphan() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session))
                let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
                guard case let .claimed(claim) = await vm.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { return XCTFail("Expected exact composer claim") }
                let preparation = try await switchPreparation(fixture)
                let (input, accepted, entered, release) = await AgentSessionActor.run {
                    let input = AgentChatItem.user("accepted carrying input", sequenceIndex: session.nextSequenceIndex)
                    let accepted = preparation.accepting(input.id, session: session)
                    session.appendItem(input)
                    return (input, accepted, AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        if saved.pendingHandoffProviderSwitchDelivery == .sending {
                            await entered.finish(())
                            await release.value()
                        }
                        return fixture.rootURL.appendingPathComponent("owned-carrier.json")
                    }
                    let prepare = Task {
                        await onSessionActor {
                            let messages = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(accepted, session: session, stopFence: .init(session: session))
                            if messages == nil { entered.finish(()) }
                            return messages
                        }
                    }
                    await entered.value()
                    let failure: @AgentSessionActor @Sendable () -> AgentSessionLinkSendFailure? = {
                        AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(session: session, endpointMatchesGrant: true, isClosing: false))
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(failure(), .targetNotIdle, "The owned sending-save gap is ordinary busy, not uncertainty or stale history")
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session))
                        release.finish(())
                    }
                    let messages = await prepare.value
                    XCTAssertNotNil(messages)
                    let ownership = await AgentSessionActor.run {
                        session.installRunID(UUID())
                        let ownership = session.beginRunAttempt(source: "test.switch.owned")
                        session.runState = .running
                        return ownership
                    }
                    _ = await vm.releaseComposerSubmitClaim(claim)
                    try await onSessionActor {
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch?.runOwnership, ownership)
                        XCTAssertEqual(failure(), .targetNotIdle)
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session))
                        guard case .failure(.targetNotIdle) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later") else { return XCTFail("Owned input must use existing busy refusal") }
                        session.appendItem(.user("a genuinely different later accepted input", sequenceIndex: session.nextSequenceIndex))
                        XCTAssertEqual(failure(), .targetNotIdle, "Age never blocks; the owned attempt still does")
                        guard case .failure(.targetNotIdle) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later") else { return XCTFail("An owned attempt must keep the chat busy") }
                        XCTAssertFalse(try vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .headlessRun(runID: XCTUnwrap(session.runID))))
                    }
                    let runService = await vm.test_initializeRunService()
                    await runService.test_publishNaturalCompletion(session)
                    await onSessionActor {
                        XCTAssertNil(session.pendingHandoff.providerSwitchDispatch, "Only the existing terminal publication callback retires retained sending proof")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertEqual(failure(), .providerSwitchUnconfirmed)
                        XCTAssertTrue(session.items.contains { $0.id == input.id })
                        guard case .failure(.providerSwitchUnconfirmed) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "later") else { return XCTFail("Settled retained sending is a true orphan") }
                    }
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    _ = await vm.releaseComposerSubmitClaim(claim)
                    throw error
                }
            }
        }

        func testEarlierSwitchProofCannotAssociateOrDispatchSuccessorRun() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("old-proof.json") }
                try await onSessionActor {
                    _ = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                    let originalRun = UUID()
                    session.installRunID(originalRun)
                    let original = session.beginRunAttempt(source: "test.switch.original")
                    session.runState = .running
                    let proof = try XCTUnwrap(session.pendingHandoff.providerSwitchDispatch)
                    XCTAssertEqual(proof.runOwnership, original)
                    XCTAssertTrue(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .headlessRun(runID: originalRun)))
                    // A foreign successor is installed before the old publication arrives. No new
                    // ordinary admission is asserted here: this is the stale-owner transport fence.
                    session.endRunAttempt(ifCurrent: original, source: "test.switch.foreignSuccessor")
                    let successorRun = UUID()
                    session.installRunID(successorRun)
                    let successor = session.beginRunAttempt(source: "test.switch.successor")
                    XCTAssertNil(proof.associatingRun(successor))
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch?.runOwnership, original)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                    XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session), "An unrelated active run must not mask a true orphan")
                    XCTAssertFalse(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .headlessRun(runID: successorRun)))
                    XCTAssertEqual(session.pendingHandoff.payload, preparation.handoff.payload)
                    XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "sent" })
                }
            }
        }

        func testNativeCodexSharedPhysicalBoundaryConfirmsExactlyOnceForNativeAndFallback() async throws {
            for dispatch in [AgentSessionLinkPromptDispatchID.codexNativeSend(UUID()), .codexFallback(queueID: UUID())] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.selectedModelRaw = "unknown-window"
                    }
                    try await installSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    var saves: [AgentProviderSwitchDelivery?] = []
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        saves.append(saved.pendingHandoffProviderSwitchDelivery)
                        return fixture.rootURL.appendingPathComponent("native.json")
                    }
                    await onSessionActor {
                        _ = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                    }
                    XCTAssertEqual(saves, [.sending])
                    await AgentSessionActor.run {
                        session.installRunID(UUID())
                        session.beginRunAttempt(source: "test.switch.nativePhysical")
                        XCTAssertTrue(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatch))
                        let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                        vm.test_linkExecution.acceptAgentSessionLinkDispatch(session: session, context: context, claim: nil)
                        vm.test_linkExecution.acceptAgentSessionLinkDispatch(session: session, context: context, claim: nil)
                    }
                    try await AsyncTestWait.waitUntil("native physical acceptance clear save") { saves.count == 2 }
                    await onSessionActor {
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                        XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.outcome == "sent" }), 1)
                        guard case .success(nil) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "next") else { return XCTFail("Positive native acceptance must not wedge the next input") }
                    }
                }
            }
        }

        func testResidentAndFirstIdleDelegationInputCarryReadySeedWithoutReviewingOwnRow() async throws {
            for resident in [true, false] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                    }
                    try await installSwitch(fixture)
                    let (rows, sessionID, stopFence) = try await AgentSessionActor.run {
                        session.draftText = "untouched draft"
                        return try (session.items.count, XCTUnwrap(session.activeAgentSessionID), AgentRunStartStopFence(session: session))
                    }
                    var starts: [String] = []
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("resident.json") }
                    vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                    if resident {
                        let resolvedTarget = try await vm.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true)
                        let target = try XCTUnwrap(resolvedTarget)
                        let result = try await vm.mcpSubmitResidentTask(target, text: "resident assigned task", workflow: nil, windowIsAvailable: { true })
                        XCTAssertEqual(result, .startedRun)
                    } else {
                        let result = await vm.submitDelegationDecision(
                            .init(decisions: [.init(outcome: "granted", targetSessionID: nil, text: "first idle decision")]),
                            tabID: session.tabID,
                            expectedSessionID: sessionID,
                            stopFence: stopFence
                        )
                        XCTAssertEqual(result, .submitted)
                    }
                    XCTAssertEqual(starts.count, 1)
                    XCTAssertTrue(starts[0].hasPrefix("<repoprompt_provider_handover "))
                    XCTAssertTrue(starts[0].contains(resident ? "resident assigned task" : "first idle decision"))
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.items.count, rows + 1)
                        XCTAssertNotNil(session.items.last?.dispatchedProviderText)
                        XCTAssertEqual(session.items.last?.delegationDecisionBatch?.text, resident ? nil : "first idle decision")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertEqual(session.draftText, "untouched draft")
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testResidentSubmissionThatCannotBeSavedKeepsTheSwitchUnconfirmed() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installUnconfirmedSwitch(fixture)
                vm.test_setAgentSessionSaver { _, _, _ in throw CocoaError(.fileWriteUnknown) }
                let (rows, handoff, sessionID) = try await AgentSessionActor.run {
                    try (session.items.map(\.id), session.pendingHandoff, XCTUnwrap(session.activeAgentSessionID))
                }
                let resolvedTarget = try await vm.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true)
                let target = try XCTUnwrap(resolvedTarget)
                do {
                    _ = try await vm.mcpSubmitResidentTask(target, text: "resident task", workflow: nil, windowIsAvailable: { true })
                    XCTFail("Nothing may be sent when its row is not saved")
                } catch let MCPError.invalidParams(detail) {
                    XCTAssertEqual(detail, AgentModeViewModel.mcpResidentUnconfirmedError)
                }
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.dropLast().map(\.id), rows)
                    XCTAssertEqual(session.items.last?.recoveryDiagnostic?.outcome, "unconfirmed")
                    XCTAssertEqual(session.pendingHandoff, handoff)
                    XCTAssertNil(session.activeComposerSubmitAttempt, "The submit claim must be released for the next input")
                }
            }
        }

        func testStopDuringHandoverSaveReportsOnlyConfirmedWithdrawal() async throws {
            enum Client { case resident, link, failedRemoval }
            for client in [Client.resident, .link, .failedRemoval] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installLinkedSwitch(fixture)
                    let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                    let text = "stop this turn"
                    let expected = "The session was stopped. The message was not delivered."
                    var stopped = false
                    var sawRemoval = false
                    vm.test_providerSwitchStart = { _, _, _ in XCTFail("Stop must precede dispatch") }
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        if saved.transcript?.turns.last?.request?.text == text {
                            stopped = true
                            await AgentSessionActor.run {
                                session.stopState.invalidateScheduledStarts()
                                session.stopState.invalidateQueuedDeliveries()
                            }
                        } else if stopped {
                            sawRemoval = true
                            if client == .failedRemoval { throw CocoaError(.fileWriteUnknown) }
                        }
                        return fixture.rootURL.appendingPathComponent("stopped.json")
                    }
                    if client == .resident {
                        let resolved = try await vm.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true)
                        let target = try XCTUnwrap(resolved)
                        do {
                            _ = try await vm.mcpSubmitResidentTask(target, text: text, workflow: nil, windowIsAvailable: { true })
                            XCTFail("Expected a refusal")
                        } catch let MCPError.invalidParams(detail) {
                            XCTAssertEqual(detail, expected)
                            XCTAssertEqual(WindowRemoteAgentControlService.remoteRejectionMessage(for: .invalidParams(detail)), expected)
                        }
                    } else {
                        let result = try await linkedSend(fixture, message: text)
                        guard case let .blocked(reason) = result else { return XCTFail("Expected a refusal") }
                        let response = AgentSessionLinkResponseRenderer.sendBlockedValue(reason, targetSessionID: sessionID).objectValue
                        XCTAssertEqual(response?["retryable"], .bool(false))
                        if client == .failedRemoval {
                            XCTAssertEqual(response?["delivered_unknown"], .bool(true))
                            XCTAssertNotEqual(response?["detail"], .string(expected))
                        } else {
                            XCTAssertEqual(response?["detail"], .string(expected))
                            XCTAssertEqual(response?["delivered"], .bool(false))
                            XCTAssertNil(response?["delivered_unknown"])
                        }
                    }
                    XCTAssertTrue(sawRemoval)
                }
            }
        }

        func testAnAgentIsToldWhenTheHandoverForItsMessageCannotBeSaved() async throws {
            for unconfirmed in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                    }
                    if unconfirmed { try await installUnconfirmedSwitch(fixture) } else { try await installSwitch(fixture) }
                    try await installControl(fixture)
                    let (sessionID, payload) = try await AgentSessionActor.run {
                        session.draftText = "untouched draft"
                        return try (XCTUnwrap(session.activeAgentSessionID), session.pendingHandoff.payload)
                    }
                    vm.test_providerSwitchStart = { _, _, _ in XCTFail("Nothing may start without a saved handover") }
                    vm.test_setAgentSessionSaver { _, _, _ in throw CocoaError(.fileWriteUnknown) }
                    do {
                        let result = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "controlled request", allowStartingRun: true)
                        XCTFail("Reported \(result) for a message that did not start")
                    } catch let MCPError.invalidParams(detail) {
                        XCTAssertEqual(detail, AgentSessionLinkSendFailure.persistenceIndeterminate.message)
                    }
                    await AgentSessionActor.run {
                        XCTAssertFalse(session.items.contains { $0.text == "controlled request" }, "A refused message leaves the chat")
                        XCTAssertEqual(session.pendingHandoff.payload, payload)
                        XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session), "The failed write may have reached the disk")
                        XCTAssertEqual(session.draftText, "untouched draft")
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                        XCTAssertFalse(session.runState.isActive)
                    }
                }
            }
        }

        /// A write that reports an error can still be on disk, with the message its sender is told was refused.
        func testARefusedMessageIsGoneFromDiskBeforeItsSenderHears() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                try await installControl(fixture)
                let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                let text = "controlled request"
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                var hasThrown = false
                let cleanup = SwitchGate()
                defer { cleanup.open() }
                vm.test_setAgentSessionSaver { saved, workspace, _ in
                    if hasThrown { await cleanup.wait() }
                    let file = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace, durability: .requireOwnCommit)
                    if !hasThrown, saved.pendingHandoffProviderSwitchDelivery == .sending {
                        hasThrown = true
                        XCTAssertEqual(saved.transcript?.turns.last?.request?.text, text)
                        throw CocoaError(.fileWriteUnknown)
                    }
                    return file
                }
                var hasHeard = false
                let refused = Task {
                    defer { hasHeard = true }
                    return try await vm.mcpDispatchInstruction(sessionID: sessionID, text: text, allowStartingRun: true)
                }
                try await AsyncTestWait.waitUntil("the row's removal is being saved") { cleanup.entered }
                XCTAssertFalse(hasHeard, "The sender must wait for the removal")
                cleanup.open()
                do {
                    let result = try await refused.value
                    XCTFail("Reported \(result) for a message that did not start")
                } catch let MCPError.invalidParams(detail) {
                    XCTAssertEqual(detail, AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
                }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                let saved = try XCTUnwrap(loaded)
                XCTAssertTrue(hasThrown)
                XCTAssertFalse(saved.transcript?.turns.contains { $0.request?.text == text } == true, "The refused message is still on disk")
                XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .sending)
                XCTAssertEqual(starts, [])

                // The retry works from what was saved.
                await AgentSessionActor.run {
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    session.hasLoadedPersistedState = false
                }
                let retried = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: text, allowStartingRun: true)
                XCTAssertEqual(retried, .startedRun)
                XCTAssertEqual(starts.count, 1)
                XCTAssertEqual(starts.first?.components(separatedBy: text).count, 2, "The provider must see the message once")
                await AgentSessionActor.run { XCTAssertEqual(session.items.count { $0.kind == .user && $0.text == text }, 1) }
            }
        }

        /// An agent's words never join what the person using the chat is typing, whichever side of the start they fail on.
        func testAnAgentsRefusedMessageNeverReachesTheDraft() async throws {
            let settings = GlobalSettingsStore.shared
            let wasEnabled = settings.optionalFeatures().isOn(.openCode)
            defer { XCTAssertTrue(settings.setFeatures([.openCode: wasEnabled])) }
            for (agent, begins) in [(AgentProviderKind.openCode, false), (.openCode, true), (.codexExec, true)] {
                XCTAssertTrue(settings.setFeatures([.openCode: true]))
                let label = "\(agent), run begins: \(begins)"
                try await withFixture(rejectRunner: { _ in }) { fixture in
                    let vm = fixture.viewModel, session = fixture.sourceSession
                    fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                    let model = agent == .codexExec ? vm.defaultModelRaw(for: agent) : "unknown-window"
                    await AgentSessionActor.run {
                        session.selectedAgent = agent
                        session.selectedModelRaw = model
                    }
                    try await installSwitch(fixture)
                    try await installControl(fixture)
                    let sessionID = try await AgentSessionActor.run {
                        session.draftText = "untouched draft"
                        return try XCTUnwrap(session.activeAgentSessionID)
                    }
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        if !begins, saved.pendingHandoffProviderSwitchDelivery == .sending {
                            XCTAssertTrue(settings.setFeatures([.openCode: false]))
                        }
                        return fixture.rootURL.appendingPathComponent("draft.json")
                    }
                    let text = "controlled request"
                    do {
                        let result = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: text, allowStartingRun: true)
                        XCTAssertTrue(begins, "\(label): reported \(result) for a message that did not start")
                        XCTAssertEqual(result, .startedRun, label)
                    } catch let MCPError.invalidParams(detail) {
                        XCTAssertFalse(begins, "\(label): \(detail ?? "")")
                        XCTAssertEqual(detail, agent.switchedOffMessage, label)
                    }
                    try await AsyncTestWait.waitUntil("the refused start settles, \(label)", timeout: 10) {
                        await AgentSessionActor.run {
                            session.activeRunOwnership == nil && session.activeComposerSubmitAttempt == nil && !session.runState.isActive
                                && session.items.contains { $0.kind == .error }
                        }
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.draftText, "untouched draft", label)
                        XCTAssertEqual(session.items.count { $0.kind == .user && $0.text == text }, begins ? 1 : 0, label)
                        let errors = session.items.filter { $0.kind == .error }.map(\.text)
                        XCTAssertEqual(errors.count, 1, "\(label): \(errors)")
                        if !begins { XCTAssertEqual(errors.first, agent.switchedOffMessage, label) }
                    }
                }
            }
        }

        func testStopWithdrawsAnAgentsMessageHeldBeforeItsHandoverIsSaved() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                try await installControl(fixture)
                let sessionID = try await AgentSessionActor.run {
                    session.draftText = "untouched draft"
                    return try XCTUnwrap(session.activeAgentSessionID)
                }
                let starts = recordStarts(fixture)
                let gate = SwitchGate()
                defer { gate.open() }
                await AgentSessionActor.run { vm.test_mcp.test_afterEpochBegan = { await gate.wait() } }
                var completions = 0
                let held = Task {
                    defer { completions += 1 }
                    return try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "held request", allowStartingRun: true)
                }
                try await AsyncTestWait.waitUntil("the message waits before its handover is saved") { gate.entered }
                var stopReturned = false
                let stop = Task {
                    await vm.cancelAgentRun(tabID: session.tabID)
                    stopReturned = true
                }
                try await AsyncTestWait.waitUntil("Stop reaches the held message") {
                    if stopReturned { return true }
                    return await AgentSessionActor.run { session.composerStartCancellation?.isWithdrawn == true }
                }
                await AgentSessionActor.run { vm.test_mcp.test_afterEpochBegan = nil }
                gate.open()
                await stop.value
                do {
                    let result = try await held.value
                    XCTFail("Reported \(result) for a stopped message")
                } catch let MCPError.invalidParams(detail) {
                    XCTAssertEqual(detail, AgentModeViewModel.staleComposerSubmitTargetMessage)
                }
                XCTAssertEqual(completions, 1)
                XCTAssertTrue(starts.all.isEmpty)
                try await AsyncTestWait.waitUntil("the composer is free") {
                    await AgentSessionActor.run { session.activeComposerSubmitAttempt == nil && session.composerStartCancellation == nil }
                }
                await AgentSessionActor.run {
                    XCTAssertFalse(session.items.contains { $0.text == "held request" })
                    XCTAssertEqual(session.draftText, "untouched draft")
                    XCTAssertFalse(session.runState.isActive)
                    session.draftText = ""
                }
                let sent = await submitFromComposer(fixture, "typed next")
                XCTAssertEqual(sent, .submitted)
                try await AsyncTestWait.waitUntil("the next message starts") { !starts.all.isEmpty }
                XCTAssertEqual(starts.all.count, 1)
                XCTAssertTrue(starts.first.user.hasSuffix("\n\ntyped next"))
                XCTAssertFalse(starts.first.user.contains("held request"))
            }
        }

        func testASecondMessageCannotDisplaceTheFirstBeforeItsHandoverIsSaved() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                try await installUnconfirmedSwitch(fixture)
                try await installControl(fixture)
                let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("held.json") }
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                let gate = SwitchGate()
                defer { gate.open() }
                await AgentSessionActor.run { vm.test_mcp.test_afterEpochBegan = { await gate.wait() } }
                let first = Task { try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "first request", allowStartingRun: true) }
                try await AsyncTestWait.waitUntil("the first message waits before its handover is saved") { gate.entered }
                let (rows, handoff) = await AgentSessionActor.run {
                    XCTAssertEqual(session.items.last?.text, "first request")
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend)
                    XCTAssertNotNil(session.pendingHandoff.providerSwitchDispatch)
                    return (session.items.map(\.id), session.pendingHandoff)
                }
                do {
                    let result = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "second request", allowStartingRun: true)
                    XCTFail("The second message was accepted as \(result)")
                } catch let MCPError.invalidParams(detail) {
                    XCTAssertEqual(detail, AgentModeViewModel.staleComposerSubmitTargetMessage)
                }
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.map(\.id), rows)
                    XCTAssertEqual(session.pendingHandoff, handoff, "The first message keeps its attempt")
                    vm.test_mcp.test_afterEpochBegan = nil
                }
                XCTAssertEqual(starts, [])
                gate.open()
                let result = try await first.value
                XCTAssertEqual(result, .startedRun)
                XCTAssertEqual(starts.count, 1)
                assertWarnsOnce(starts.first ?? "", history: "uncertain message", input: "first request", "held")
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.map(\.id), rows)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                }
            }
        }

        func testASteerWhoseRunIsOverCannotCarryTheSwitch() async throws {
            enum Run: CaseIterable { case ended, replaced, working }
            for agent in [AgentProviderKind.codexExec, .openCode] {
                for run in Run.allCases {
                    for delivery in [AgentProviderSwitchDelivery.ready, .sending] {
                        try await verifyLateSteer(
                            agent,
                            delivery: delivery,
                            refusal: run == .working
                                ? AgentSessionLinkSendFailure.targetNotIdle.message : AgentModeViewModel.staleComposerSubmitTargetMessage,
                            label: "\(agent), \(run), \(delivery)"
                        ) { session, steered in
                            guard run != .working else { return }
                            session.endRunAttempt(ifCurrent: steered, source: "test.switch.lateSteer")
                            guard run == .replaced else { return session.runState = .completed }
                            session.installRunID(UUID())
                            session.beginRunAttempt(source: "test.switch.lateSteer.next")
                        }
                    }
                }
            }
        }

        /// Prepares a steer for a running turn, changes that run, and only then submits the steer.
        private func verifyLateSteer(
            _ agent: AgentProviderKind, delivery: AgentProviderSwitchDelivery, refusal: String, label: String,
            changeRun: @escaping @AgentSessionActor (AgentTabSession, AgentRunOwnership) -> Void
        ) async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                let model = agent == .codexExec ? vm.defaultModelRaw(for: agent) : "unknown-window"
                await AgentSessionActor.run {
                    session.selectedAgent = agent
                    session.selectedModelRaw = model
                }
                try await installSwitch(fixture)
                try await installControl(fixture)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("steer.json") }
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                // Never launched. A steer goes to the provider only while it has a controller.
                let controller = agent == .codexExec ? nil : try ACPAgentSessionController(
                    provider: AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: "/usr/bin/false"),
                    runRequest: ACPRunRequest(
                        agentKind: agent, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil
                    )
                )
                let (sessionID, rows, handoff, steered) = try await AgentSessionActor.run {
                    session.pendingHandoff.providerSwitchDelivery = delivery
                    session.installRunID(UUID())
                    let steered = session.beginRunAttempt(source: "test.switch.steered")
                    session.runState = .running
                    session.acpController = controller
                    XCTAssertEqual(
                        vm.test_linkExecution.inputRouting(for: session, hasImages: false).composer,
                        agent == .codexExec ? .codex : .steer(.acpPrompt), label
                    )
                    return try (XCTUnwrap(session.activeAgentSessionID), session.items.map(\.id), session.pendingHandoff, steered)
                }
                let host = await AgentSessionActor.run { vm.test_runtimeHost }
                var attemptID: UUID?
                var finished = false
                let steer = Task {
                    defer { finished = true }
                    return try await host.w25_mcpDispatchInstruction(
                        sessionID: sessionID, text: "late steer", allowStartingRun: true, workflow: nil,
                        hasRemoteAttachments: false, remoteInterviewFirst: nil, toolExecutionRuntime: nil,
                        isHostCurrent: { true }, validateInitialStart: nil, ensureRunService: {},
                        submitTurn: { tabID, text, codexAttemptID, steeredRun in
                            attemptID = codexAttemptID
                            await AgentSessionActor.run { changeRun(session, steered) }
                            var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                            let result = await vm.submitUserTurn(
                                text: text, tabID: tabID, codexAttemptID: codexAttemptID, steeredRun: steeredRun,
                                isLocalComposerInput: false, scheduledProviderSwitchSubmission: { pending = $0 }
                            )
                            return (result, pending)
                        }
                    )
                }
                do {
                    try await AsyncTestWait.waitUntil("the late steer is answered, \(label)") { finished }
                } catch {
                    await AgentSessionActor.run { _ = session.codexSteerAckTracker.test_cancelOpenAttempts() }
                    _ = await steer.result
                    throw error
                }
                do {
                    let result = try await steer.value
                    XCTFail("\(label): the late steer was accepted as \(result)")
                } catch let MCPError.invalidParams(detail) {
                    XCTAssertEqual(detail, refusal, label)
                }
                XCTAssertEqual(attemptID != nil, agent == .codexExec, label)
                XCTAssertEqual(starts, [], label)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.codexSteerAckTracker.test_openAttemptIDs, [], label)
                    XCTAssertEqual(session.items.map(\.id), rows, label)
                    XCTAssertEqual(session.pendingHandoff, handoff, label)
                    XCTAssertNil(session.activeComposerSubmitAttempt, label)
                    if let current = session.activeRunOwnership {
                        session.endRunAttempt(ifCurrent: current, source: "test.switch.lateSteer.end")
                    }
                    session.runState = .completed
                    session.acpController = nil
                }
                let next = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "late steer", allowStartingRun: true)
                XCTAssertEqual(next, .startedRun, label)
                XCTAssertEqual(starts.count, 1, label)
                XCTAssertEqual(starts.first?.components(separatedBy: "late steer").count, 2, label)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.count { $0.kind == .user && $0.text == "late steer" }, 1, label)
                }
            }
        }

        func testAManagedTurnWhoseRunEndedReleasesTheChat() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel, session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                vm.test_providerSwitchStart = { _, _, _ in XCTFail("A managed turn never starts a run") }
                let (turn, rows) = try await AgentSessionActor.run {
                    let endpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                    return (
                        AgentNoncomposerTurn(endpoint: endpoint, providerText: "managed text", sink: AgentSessionLinkManagedSteerSink()),
                        session.items.map(\.id)
                    )
                }
                let scheduled = await vm.submitPreparedUserTurn(
                    tabID: session.tabID, session: session, trimmedText: "managed text", attachmentsToSend: [], taggedFilesToSend: [],
                    activeWorkflow: nil, managedTurn: turn, isLocalComposerInput: false
                )
                XCTAssertEqual(scheduled, .submitted)
                try await AsyncTestWait.waitUntil("the withdrawn turn releases the chat") {
                    await AgentSessionActor.run { turn.sink.outcome != nil && session.activeComposerSubmitAttempt == nil }
                }
                await AgentSessionActor.run { XCTAssertEqual(session.items.map(\.id), rows) }
            }
        }

        func testNonLocalAcceptedRowKeepsSwitchOwnershipUntilRunAssociation() async throws {
            // Session-link and MCP sends release their composer claim before the spawned run
            // registers ownership; the durably accepted row must carry the attempt across that
            // window or readiness transiently reports unconfirmed/needs-review.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                let (item, sessionID) = try await AgentSessionActor.run {
                    let item = AgentChatItem.user("non-local input", sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(item)
                    _ = preparation.accepting(item.id, session: session)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session))
                    session.pendingHandoff.providerSwitchDelivery = .sending
                    session.pendingHandoff.isStagedForSend = true
                    XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                    return try (item, XCTUnwrap(session.activeAgentSessionID))
                }
                let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(
                    tabID: session.tabID, sessionID: sessionID,
                    tabName: "Target", isWindowClosing: false
                ))
                try await AgentSessionActor.run {
                    let inputs = AgentModeViewModel.sendReadinessInputs(session: session, candidate: candidate, status: .idle)
                    XCTAssertTrue(inputs.runStateIsActive, "idle_for_send must agree with send admission during the dispatch window")
                    _ = try session.removeItem(at: XCTUnwrap(session.items.firstIndex { $0.id == item.id }))
                    session.pendingHandoff.providerSwitchDispatch = nil
                    XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session))
                    XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                }
            }
        }

        func testRestoredDifferingNewestTurnsPayloadUnhidesRowInsteadOfMislabelingHistory() async throws {
            // A saved newest-turns carrier that omits older history predates a budget that now fits
            // full history; retaining it on the Full history row would mislabel real omissions.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                /// The saved payload omits turn 0, which the fresh (short) history would include.
                func tinyTurn(_ text: String, _ index: Int) -> AgentTranscriptTurn {
                    let request = AgentChatItem.user(text, sequenceIndex: index)
                    return AgentTranscriptTurn(
                        request: .init(from: request), responseSpans: [], conclusionActivityID: nil,
                        terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp
                    )
                }
                let projection = try AgentProviderHandover.project(AgentTranscript(turns: [
                    tinyTurn(String(repeating: "x", count: 40000), 0), tinyTurn("recent", 1)
                ]))
                let source = try AgentProviderHandover.Source(provider: "source", model: "source-model")
                let budget = AgentProviderHandover.Budget(catalogWindow: 24000, instructions: [], composedInput: "", isPreview: false)
                let carrier = try XCTUnwrap(AgentProviderHandover.newestCompleteTurns(
                    projection, source: source, historyReference: nil, budget: budget
                ))
                let payload = AgentProviderHandover.render(carrier)
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                    session.pendingHandoff = .init(
                        payload: payload, createdAt: Date(),
                        sourceItemID: session.items.last?.id, providerSwitchDelivery: .ready
                    )
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                try await AsyncTestWait.waitUntil("review settled") { vm.providerSwitchPreview?.building == false }
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertNil(preview.choices.first { $0.mode == .history }?.unavailable, "Precondition: fresh full history fits")
                let recent = try XCTUnwrap(preview.choices.first { $0.mode == .newestTurns })
                XCTAssertFalse(recent.hidden, "A differing restored payload must surface on its own row")
                XCTAssertEqual(recent.retainedPayload, payload)
                XCTAssertNil(preview.choices.first { $0.mode == .history }?.retainedPayload)
                XCTAssertEqual(preview.selected, .newestTurns)
            }
        }

        func testInstructionWaitReplyFlowsDuringOwnedBoundSwitchSend() async throws {
            // While the carrying dispatch is bound and its turn waits for user instruction, only the
            // continuation reply may pass; every other input keeps the retryable busy refusal so no
            // cancel can reach the prompt carrying the handover.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                }
                try await installSwitch(fixture)
                let preparation = try await switchPreparation(fixture)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("wait-switch.json") }
                let rows = await onSessionActor {
                    _ = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.switch.waitReply")
                    session.runState = .running
                    XCTAssertTrue(vm.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .codexNativeSend(UUID())))
                    return session.items.map(\.id)
                }
                var steerTask: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                let steerSubmitted = await vm.submitUserTurn(
                    text: "steer during flight",
                    tabID: session.tabID,
                    scheduledProviderSwitchSubmission: { steerTask = $0 }
                )
                XCTAssertEqual(steerSubmitted, .submitted)
                guard case .blocked = try await (XCTUnwrap(steerTask)).value else {
                    return XCTFail("A steer during the bound in-flight window must stay a busy refusal")
                }
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.map(\.id), rows, "A refused steer must not append a row that could stale the carrier")
                }
                let waiting = Task { try await vm.waitForNextUserInstruction(tabID: session.tabID, timeoutSeconds: 10) }
                do {
                    try await AsyncTestWait.waitUntil("continuation installed") {
                        await AgentSessionActor.run { session.instructionContinuation != nil }
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.runState, .waitingForUser, "The real wait must own the waiting state the gate keys on")
                    }
                    _ = await vm.submitUserTurn(text: "the answer", tabID: session.tabID)
                    let response = try await waiting.value
                    XCTAssertEqual(response.text, "the answer", "The turn's own continuation reply must reach the held input")
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session), "A bound handover is en route, never stale")
                        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                        session.instructionTimeoutTask?.cancel()
                        session.instructionWait?.timeoutTask = nil
                        session.instructionContinuation?.resume(throwing: CancellationError())
                        session.instructionWait = nil
                        session.waitingPrompt = nil
                    }
                    waiting.cancel()
                } catch {
                    await AgentSessionActor.run {
                        session.instructionTimeoutTask?.cancel()
                        session.instructionWait?.timeoutTask = nil
                        session.instructionContinuation?.resume(throwing: CancellationError())
                        session.instructionWait = nil
                        session.waitingPrompt = nil
                    }
                    waiting.cancel()
                    throw error
                }
            }
        }

        func testReadyHandoverObserverLostDuringDeliveryFlushLeavesLocalSendUsable() async throws {
            try await verifyHandoverUndo(.observerLost)
        }

        func testReadyHandoverSenderCancelledDuringSaveLeavesLocalSendUsable() async throws {
            try await verifyHandoverUndo(.cancelled)
        }

        func testReadyHandoverStartupRefusedAfterStagingLeavesLocalSendUsable() async throws {
            try await verifyHandoverUndo(.startupRefused)
        }

        func testHandoverStopAfterStagingBeforeRunAssociationLeavesLocalSendUsable() async throws {
            try await verifyHandoverUndo(.afterStaging)
        }

        func testReadyHandoverQueuedTextReturnsToComposerAfterUndo() async throws {
            try await verifyHandoverUndo(.queued)
        }

        func testReadyHandoverUnconfirmedRemovalReportsIndeterminate() async throws {
            try await verifyHandoverUndo(.confirmationFailed)
        }

        func testStagingSaveThrowsAfterWriteRestoresReadyHandover() async throws {
            try await verifyHandoverUndo(.stagingFailed)
        }

        func testStagingSaveThrowsAfterWriteRestoresQueuedTextAboveDraftOnce() async throws {
            try await verifyHandoverUndo(.queuedStagingFailed)
        }

        private enum WithheldInput { case observerLost, cancelled, startupRefused, afterStaging, queued, confirmationFailed, stagingFailed, queuedStagingFailed }

        private func verifyHandoverUndo(_ cause: WithheldInput) async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installLinkedSwitch(fixture)
                let original = await AgentSessionActor.run { session.pendingHandoff }
                let text = "withdraw this request"
                let file = fixture.rootURL.appendingPathComponent("delivery.json")
                let failStaging = cause == .stagingFailed || cause == .queuedStagingFailed
                let queued = cause == .queued || cause == .queuedStagingFailed
                let recovered = cause == .queuedStagingFailed ? text + "\nexisting draft" : text
                var starts: [String] = []
                var sawRequest = false
                var sawStaging = false
                var confirmed = false
                var cancel: (() -> Void)?
                vm.test_providerSwitchStart = { target, user, _ in
                    if cause == .afterStaging, user.contains(text) {
                        target.stopState.invalidateScheduledStarts()
                        target.stopState.invalidateQueuedDeliveries()
                        return
                    }
                    await MainActor.run { starts.append(user) }
                }
                vm.test_setAgentSessionSaver { saved, _, _ in
                    if failStaging {
                        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
                    }
                    if saved.transcript?.turns.last?.request?.text == text {
                        if !sawRequest, cause == .cancelled {
                            cancel?()
                        }
                        sawRequest = true
                        if saved.pendingHandoffProviderSwitchDelivery == .sending {
                            let firstStaging = !sawStaging
                            sawStaging = true
                            if firstStaging, failStaging {
                                throw CocoaError(.fileWriteUnknown)
                            }
                            if cause == .startupRefused {
                                await AgentSessionActor.run { session.stopState.invalidateScheduledStarts() }
                            }
                        }
                    } else if sawRequest, saved.pendingHandoffProviderSwitchDelivery == .ready {
                        XCTAssertFalse(Task.isCancelled)
                        if cause == .confirmationFailed {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        if queued, !confirmed {
                            XCTAssertEqual(saved.pendingComposerQueueRecovery?.map(\.text), [recovered])
                        }
                        confirmed = true
                    }
                    return file
                }
                if queued {
                    if cause == .queuedStagingFailed {
                        await AgentSessionActor.run { session.draftText = "existing draft" }
                    }
                    try await queueInputForWithdrawal(fixture, text: text, allowStartup: failStaging)
                    try await AsyncTestWait.waitUntil("queued input returned") {
                        await AgentSessionActor.run { !session.hasDirectFollowUps && session.draftText == recovered }
                    }
                } else {
                    let sender = Task {
                        try await self.linkedSend(fixture, message: text) {
                            (cause != .observerLost && cause != .confirmationFailed) || !session.items.contains { $0.text == text }
                        }
                    }
                    cancel = { sender.cancel() }
                    let result = try await sender.value
                    cancel = nil
                    if cause == .confirmationFailed {
                        XCTAssertEqual(result, .blocked(.persistenceIndeterminate))
                    } else if cause == .afterStaging {
                        XCTAssertEqual(result, .blocked(.targetStopped))
                    } else {
                        XCTAssertEqual(result, .blocked(.targetBusy))
                    }
                }
                XCTAssertTrue(sawRequest)
                XCTAssertEqual(sawStaging, failStaging || [.startupRefused, .afterStaging].contains(cause))
                XCTAssertEqual(starts, [])
                if failStaging {
                    let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                    XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .ready)
                    XCTAssertEqual(saved.pendingHandoffPayload, original.payload)
                    XCTAssertFalse(saved.transcript?.turns.contains { $0.request?.text == text } == true)
                    if queued {
                        XCTAssertEqual(saved.pendingComposerQueueRecovery?.map(\.text), [recovered])
                    }
                }
                XCTAssertEqual(confirmed, cause != .confirmationFailed)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff, original)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    XCTAssertFalse(session.items.contains { $0.text == text })
                    XCTAssertFalse(AgentSessionLinkDeliveryReadiness.providerSwitchNeedsReview(session))
                    XCTAssertFalse(AgentSessionLinkDeliveryReadiness.providerSwitchHasOwnedCarryingAttempt(session))
                }
                if cause == .confirmationFailed {
                    return
                }
                let local = queued ? recovered : "continue locally"
                vm.storeDraftText(for: session.tabID, local)
                let claim = try await composerClaim(fixture, text: local)
                let result = await vm.executeComposerSubmitAttempt(text: local, claim: claim)
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("local handover dispatch") { !starts.isEmpty }
                let payload = try XCTUnwrap(original.payload)
                XCTAssertEqual(starts, [payload + "\n\n" + local])
            }
        }

        func testHandoverBootstrapRefusalAfterAttemptRestoresLocalSend() async throws {
            try await verifyRunnerRefusal(.codexExec, queued: false)
        }

        func testHandoverFactoryFailureAfterAttemptReturnsQueuedInput() async throws {
            try await verifyRunnerRefusal(.openCode, queued: true)
        }

        func testHandoverStartSlotRefusalAfterAcceptanceRestoresLocalSend() async throws {
            try await verifyRunnerRefusal(.openCode, queued: false, refusesStartSlot: true)
            try await verifyRunnerRefusal(.claudeCode, queued: false, refusesStartSlot: true)
        }

        func testHandoverStartSlotRefusalAfterAcceptanceReturnsQueuedInput() async throws {
            try await verifyRunnerRefusal(.openCode, queued: true, refusesStartSlot: true)
        }

        func testTypedHandoverMessageComesBackSendableWhenItsStartIsRefused() async throws {
            try await verifyRunnerRefusal(.openCode, queued: false, typed: true, refusesStartSlot: true)
            try await verifyRunnerRefusal(.claudeCode, queued: false, typed: true, refusesStartSlot: true)
            try await verifyRunnerRefusal(.codexExec, queued: false, typed: true)
        }

        /// A wake has no message of its own, so nothing but the handover can go back.
        func testIdleWakeWithRefusedStartSlotLeavesHandoverForTheNextMessage() async throws {
            for periodic in [false, true] {
                var refusals = 0
                try await withFixture(rejectRunner: { _ in refusals += 1 }, refusesStartSlot: true) { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    try await installLinkedSwitch(fixture)
                    var lastSave: AgentSession?
                    vm.test_setAgentSessionSaver { saved, _, _ in
                        lastSave = saved
                        return fixture.rootURL.appendingPathComponent("refused-wake.json")
                    }
                    let (original, rows, endpoint) = try await AgentSessionActor.run {
                        session.installRunID(UUID())
                        let endpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                        return (session.pendingHandoff, session.items.count(where: { $0.kind == .user }), endpoint)
                    }
                    if periodic {
                        await onSessionActor {
                            vm.test_linkExecution.agentSessionLinkPeriodicObserverIsLive = { _ in true }
                            session.oversight.periodicIdleWakeEnabled = true
                            session.oversight.periodicIdleWakeAllowsStandalone = true
                            let attempt = AgentSessionLinkAutoWakeAttempt(
                                wakeID: UUID(), observerEndpoint: endpoint, queueEpoch: nil, queueRevision: 0,
                                wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                                physicalOutcome: .notAttempted, phase: .scheduled, task: nil,
                                stopFence: .init(session: session)
                            )
                            session.oversight.pendingAutoWake = attempt
                            await vm.test_linkExecution.agentSessionLinkRunPeriodicAttempt(attempt, session: session)
                            session.oversight.periodicIdleWakeEnabled = false
                        }
                    } else {
                        try await publishSwitchWake(fixture, endpoint: endpoint)
                    }
                    try await AsyncTestWait.waitUntil("refused wake settled", timeout: 10) {
                        guard refusals > 0 else { return false }
                        return await AgentSessionActor.run {
                            guard session.activeRunOwnership == nil, session.oversight.pendingAutoWake == nil else { return false }
                            session.oversight.autoWakeOnUpdates = false
                            return true
                        }
                    }
                    try await AsyncTestWait.waitUntil("ready handover saved", timeout: 10) {
                        lastSave?.pendingHandoffProviderSwitchDelivery == .ready
                    }
                    await AgentSessionActor.run {
                        XCTAssertEqual(AgentSessionLinkExecutionRuntime.providerSwitchDelivery(session), .ready)
                        XCTAssertEqual(session.pendingHandoff.payload, original.payload)
                        XCTAssertEqual(session.items.count(where: { $0.kind == .user }), rows)
                    }
                    var starts: [String] = []
                    vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                    vm.storeDraftText(for: session.tabID, "continue locally")
                    let claim = try await composerClaim(fixture, text: "continue locally")
                    let result = await vm.executeComposerSubmitAttempt(text: "continue locally", claim: claim)
                    XCTAssertEqual(result, .submitted)
                    try await AsyncTestWait.waitUntil("message after refused wake") { !starts.isEmpty }
                    let payload = try XCTUnwrap(original.payload)
                    XCTAssertEqual(starts, [payload + "\n\ncontinue locally"])
                }
            }
        }

        /// An unclaimed handover was never written. A claimed one may have been, so it waits for a review.
        func testEndedRunMakesOnlyAnUnclaimedHandoverSendable() async throws {
            for claimed in [false, true] {
                try await withFixture { fixture in
                    let session = fixture.sourceSession
                    try await installLinkedSwitch(fixture)
                    let preparation = try await switchPreparation(fixture)
                    var saves: [AgentProviderSwitchDelivery?] = []
                    fixture.viewModel.test_setAgentSessionSaver { saved, _, _ in
                        saves.append(saved.pendingHandoffProviderSwitchDelivery)
                        return fixture.rootURL.appendingPathComponent("claim.json")
                    }
                    await onSessionActor {
                        let links = fixture.viewModel.test_linkExecution
                        let messages = await links.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
                        XCTAssertNotNil(messages)
                        let runID = UUID()
                        session.installRunID(runID)
                        let ownership = session.beginRunAttempt(source: "test.switch.claim")
                        if claimed {
                            XCTAssertTrue(links.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: .headlessRun(runID: runID)))
                        }
                        XCTAssertEqual(AgentSessionLinkExecutionRuntime.providerSwitchDelivery(session), .sending, "A live run keeps it")
                        XCTAssertTrue(session.endRunAttempt(ifCurrent: ownership, source: "test.switch.claim"))
                        session.isDirty = true
                        _ = await fixture.viewModel.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.workspace.id)
                        switch await links.providerSwitchSendAdmission(session: session, input: "again") {
                        case let .success(next):
                            XCTAssertFalse(claimed)
                            XCTAssertEqual(next?.handoff.payload, preparation.handoff.payload)
                        case let .failure(failure):
                            XCTAssertTrue(claimed)
                            XCTAssertEqual(failure, .providerSwitchUnconfirmed)
                        }
                    }
                    XCTAssertEqual(saves.first, .sending, "A start saves sending before it may write")
                    XCTAssertEqual(saves.last, claimed ? .sending : .ready)
                }
            }
        }

        /// The person sends again while the failed start is still cleaning up.
        func testLateEndOfAFailedStartLeavesTheRetryAlone() async throws {
            var refusals = 0
            try await withFixture(rejectRunner: { _ in refusals += 1 }) { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let text = "send this again"
                let retrySave = TestReleaseFence(name: "retry saves its handover")
                defer { retrySave.release() }
                try await installLinkedSwitch(fixture)
                var holdsRetry = false
                vm.test_setAgentSessionSaver { saved, _, _ in
                    if holdsRetry, saved.pendingHandoffProviderSwitchDelivery == .sending { await retrySave.enterAndWait() }
                    return fixture.rootURL.appendingPathComponent("retry.json")
                }
                vm.storeDraftText(for: session.tabID, text)
                let first = try await composerClaim(fixture, text: text)
                _ = await vm.executeComposerSubmitAttempt(text: text, claim: first)
                try await AsyncTestWait.waitUntil("first message comes back", timeout: 10) {
                    guard refusals == 1 else { return false }
                    return await AgentSessionActor.run {
                        session.draftText == text && session.activeComposerSubmitAttempt == nil && session.activeRunOwnership == nil
                    }
                }
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                holdsRetry = true
                let second = try await composerClaim(fixture, text: text)
                let retry = Task { await vm.executeComposerSubmitAttempt(text: text, claim: second) }
                guard await retrySave.waitUntilEntered() else { return }
                try await AgentSessionActor.run {
                    let staged = session.pendingHandoff
                    let ended = try XCTUnwrap(session.lastTerminalCommitRevision)
                    vm.test_linkExecution.providerSwitchRunSettled(session, revision: ended, publication: .accepted(successorEpoch: nil))
                    XCTAssertEqual(session.pendingHandoff, staged)
                    XCTAssertNotNil(staged.providerSwitchDispatch)
                }
                retrySave.release()
                let result = await retry.value
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("retry reaches the provider") { !starts.isEmpty }
                let (payload, rows) = await AgentSessionActor.run {
                    (session.pendingHandoff.payload, session.items.count(where: { $0.kind == .user && $0.text == text }))
                }
                XCTAssertEqual(rows, 1)
                let handover = try XCTUnwrap(payload)
                XCTAssertEqual(starts, [handover + "\n\n" + text])
            }
        }

        /// The start slot is granted, but the provider process fails before the first prompt.
        func testFailedProviderProcessBeforeThePromptLeavesTheChatSendable() async throws {
            try await verifyRunnerRefusal(.openCode, queued: false, typed: true, failsBootstrap: true)
            try await verifyRunnerRefusal(.openCode, queued: false, failsBootstrap: true)
        }

        /// The runner accepts the start before it asks for its start slot, which fails when the server cannot be enabled.
        private func verifyRunnerRefusal(
            _ agent: AgentProviderKind, queued: Bool, typed: Bool = false, refusesStartSlot: Bool = false, failsBootstrap: Bool = false
        ) async throws {
            var refusals: [AgentProviderKind] = []
            try await withFixture(rejectRunner: { refusals.append($0) }, refusesStartSlot: refusesStartSlot, failsBootstrap: failsBootstrap) { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                fixture.window.promptManager.apiSettingsViewModel?.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("provider availability") { vm.agentAvailabilityContext.claudeCodeAvailable }
                let model = vm.defaultModelRaw(for: agent)
                await AgentSessionActor.run {
                    session.selectedAgent = agent
                    session.selectedModelRaw = model
                }
                try await installSwitch(fixture)
                let original = await AgentSessionActor.run { session.pendingHandoff }
                let text = "request before transport"
                var lastSave: AgentSession?
                vm.test_setAgentSessionSaver { saved, _, _ in
                    lastSave = saved
                    return fixture.rootURL.appendingPathComponent("runner.json")
                }
                if queued {
                    try await queueInputForWithdrawal(fixture, text: text, allowStartup: true)
                    try await AsyncTestWait.waitUntil("queued attempt settled") {
                        await AgentSessionActor.run { !session.hasDirectFollowUps }
                    }
                } else if typed {
                    let file = fixture.rootURL.appendingPathComponent("unsent.png")
                    try Data("unsent".utf8).write(to: file)
                    let image = AgentFileAttachment(source: .localFile(path: file.path), title: "Unsent")
                    if failsBootstrap { await AgentSessionActor.run { session.pendingFileAttachments = [image] } }
                    vm.storeDraftText(for: session.tabID, text)
                    let claim = try await composerClaim(fixture, text: text)
                    let result = await vm.executeComposerSubmitAttempt(text: text, claim: claim)
                    XCTAssertEqual(result, .submitted)
                    try await AsyncTestWait.waitUntil("typed message back in the composer and saved", timeout: 10) {
                        guard let lastSave, lastSave.pendingHandoffProviderSwitchDelivery == .ready,
                              lastSave.transcript?.turns.contains(where: { $0.request?.text == text }) != true,
                              !refusals.isEmpty else { return false }
                        return await AgentSessionActor.run {
                            session.draftText == text && session.activeComposerSubmitAttempt == nil && session.activeRunOwnership == nil
                        }
                    }
                    if failsBootstrap {
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.pendingFileAttachments, [image])
                            session.pendingFileAttachments = []
                        }
                        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
                    }
                } else {
                    let result = try await linkedSend(fixture, message: text)
                    XCTAssertEqual(result, .blocked(.targetBusy))
                }
                XCTAssertEqual(refusals, [refusesStartSlot ? .codexExec : agent])
                let saved = try XCTUnwrap(lastSave)
                XCTAssertEqual(saved.pendingHandoffProviderSwitchDelivery, .ready)
                XCTAssertFalse(saved.transcript?.turns.contains { $0.request?.text == text } == true)
                if queued { XCTAssertEqual(saved.pendingComposerQueueRecovery?.map(\.text), [text]) }
                await AgentSessionActor.run {
                    XCTAssertNil(session.activeRunOwnership)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    XCTAssertEqual(AgentSessionLinkExecutionRuntime.providerSwitchDelivery(session), .ready)
                    XCTAssertEqual(session.pendingHandoff.payload, original.payload)
                    if !typed { XCTAssertEqual(session.pendingHandoff, original) }
                    XCTAssertFalse(session.items.contains { $0.text == text })
                    if queued || typed { XCTAssertEqual(session.draftText, text) }
                }
                // Only the next local turn may bypass transport.
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                let local = queued || typed ? text : "continue locally"
                vm.storeDraftText(for: session.tabID, local)
                let claim = try await composerClaim(fixture, text: local)
                let result = await vm.executeComposerSubmitAttempt(text: local, claim: claim)
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("local turn after refused start") { !starts.isEmpty }
                let payload = try XCTUnwrap(original.payload)
                XCTAssertEqual(starts, [payload + "\n\n" + local])
            }
        }

        private func queueInputForWithdrawal(_ fixture: Fixture, text: String, allowStartup: Bool) async throws {
            try await onSessionActor {
                let session = fixture.sourceSession
                let runtime = fixture.viewModel.test_linkExecution
                let endpoint = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                let command = try XCTUnwrap(runtime.admit(endpoint: endpoint))
                session.runState = .running
                let result = await AgentSessionResidentInput(runtime: runtime).submit(
                    session: session, endpoint: endpoint, displayText: text, frame: text, workflow: nil, attachments: [],
                    externalInputMetadata: .init(origin: .agentsMap), originatingCommand: command,
                    context: .init(environment: { runtime.commands.managedInputEnvironment(session) }, claimIdleTurn: {
                        runtime.claimEmptyComposer(sessionID: endpoint.sessionID, tabID: session.tabID, session: session)
                    }, revalidate: { allowStartup || !session.items.contains { $0.text == text } }),
                    when: .afterTurn, targetIsCurrent: { true }
                )
                session.runState = .completed
                session.noteMonitorObservationInputsChanged()
                guard case .active(_, .delivered(.queuedFollowUp), _) = result else { return XCTFail("Expected a queued turn") }
            }
        }

        private func installLinkedSwitch(_ fixture: Fixture) async throws {
            await AgentSessionActor.run {
                fixture.sourceSession.selectedAgent = .openCode
                fixture.sourceSession.selectedModelRaw = "unknown-window"
            }
            try await installSwitch(fixture)
        }

        /// A long overseer chat: the handover filled the new model's window when it was prepared, and
        /// the linked chats listed since then have taken the room its first message needs.
        private func installFullHandoverThenLinks(_ fixture: Fixture, rows: Int = 4400, links: Int = 42) async throws {
            await configureExplicitPolicyProvider(fixture)
            let vm = fixture.viewModel
            let session = fixture.sourceSession
            let source = try AgentProviderHandover.Source(provider: "Codex CLI", model: "source-model")
            let body = String(repeating: "retained chat text ", count: 16)
            let (transcript, items, next, state, budget, reference) = await onSessionActor {
                session.setItemsSilently((0 ..< rows).map { index in
                    index % 4 == 0 ? .user("request \(index) \(body)", sequenceIndex: index) : .assistant("reply \(index) \(body)", sequenceIndex: index)
                }, reason: .persistedSessionHydration)
                let links = vm.test_linkExecution
                return (session.transcript, session.items, session.nextSequenceIndex, session.runState, links.providerSwitchPreviewBudget(
                    session, destination: .openCode, model: session.selectedModelRaw,
                    instructions: links.providerSwitchInstructionStrings(session), composedInput: ""
                ), links.providerSwitchHistoryReference(session, destination: .openCode))
            }
            let carriers = try await AgentSessionHandoffRuntime.providerSwitchProjectedCarriers(
                transcript: transcript, items: items, nextSequence: next, state: state,
                originalSlot: .init(), stale: false, source: source, reference: reference, budget: budget
            )
            XCTAssertFalse(budget.fits(carriers.full), "The whole chat must be too long for this model")
            let payload = try AgentProviderHandover.render(XCTUnwrap(carriers.recent))
            try await AgentSessionActor.run {
                session.pendingHandoff = .init(payload: payload, createdAt: Date(), sourceItemID: carriers.cutoff, providerSwitchDelivery: .ready)
                let endpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
                vm.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: endpoint.sessionID, linkSetRevision: 1,
                    items: (0 ..< links).map { index in
                        .init(
                            targetSessionID: UUID(), displayName: "Release 90 development lane number \(index)",
                            capabilityNames: ["poll", "read", "send_when_idle", "wait", "manage"],
                            reference: .init(linkID: UUID(), generation: 1)
                        )
                    }
                ), to: endpoint)
                vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            }
        }

        func testShortMessageAfterSwitchSendsWhenLinksGrewSinceHandover() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installFullHandoverThenLinks(fixture)
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("long-chat.json") }
                var starts: [String] = []
                vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                vm.storeDraftText(for: session.tabID, "carry on")
                let claim = try await composerClaim(fixture, text: "carry on")
                let clock = ContinuousClock()
                let started = clock.now
                let result = await vm.executeComposerSubmitAttempt(text: "carry on", claim: claim)
                print("PROVIDER_SWITCH_FIT rows=4400 links=42 submit=\(started.duration(to: clock.now)) result=\(result)")
                guard result == .submitted else { return XCTFail("\(result)") }
                try await AsyncTestWait.waitUntil("the message reaches the new provider") { !starts.isEmpty }
                XCTAssertEqual(starts.count, 1)
                let sent = try XCTUnwrap(starts.first)
                XCTAssertTrue(sent.hasPrefix("<repoprompt_provider_handover version=\"1\" mode=\"newest_turns\""), String(sent.prefix(200)))
                XCTAssertTrue(sent.contains("reply 4399 "), "The newest turn must be carried")
                XCTAssertTrue(sent.contains("carry on"))
                await AgentSessionActor.run {
                    XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text == "carry on" }), 1)
                }
            }
        }

        /// The fit walks the whole chat, so it must finish while the main thread is blocked,
        /// and other chat work must go ahead of it.
        func testHandoverFitHoldsUpNeitherTheMainThreadNorOtherChats() async throws {
            @AgentSessionActor final class Steps { var order: [String] = [] }
            try await withFixture { fixture in
                let session = fixture.sourceSession
                try await installFullHandoverThenLinks(fixture)
                let (transcript, items, next, handoff) = await onSessionActor {
                    (session.transcript, session.items, session.nextSequenceIndex, session.pendingHandoff)
                }
                let done = DispatchSemaphore(value: 0)
                let steps = await AgentSessionActor.run { Steps() }
                let fit = Task { @AgentSessionActor in
                    let clock = ContinuousClock()
                    let started = clock.now
                    let otherChat = Task { @AgentSessionActor in steps.order.append("other chat") }
                    let fitted = await AgentSessionHandoffRuntime.providerSwitchSendText(
                        transcript: transcript, items: items, nextSequence: next, state: .completed,
                        handoff: handoff, stale: false, reference: nil,
                        allowance: .init(agent: .openCode, window: nil, instructions: [], parkedNote: nil, composedInput: "go")
                    )
                    steps.order.append("fit")
                    print("PROVIDER_SWITCH_FIT_ONLY rows=4400 elapsed=\(started.duration(to: clock.now)) bytes=\(fitted.text.utf8.count)")
                    await otherChat.value
                    done.signal()
                    return fitted.text
                }
                Self.blockMainThread(until: done)
                let text = await fit.value
                XCTAssertTrue(text.contains("reply 4399 "))
                XCTAssertLessThanOrEqual(text.utf8.count, AgentProviderHandover.SendAllowance.targetBytes + 2)
                let order = await AgentSessionActor.run { steps.order }
                XCTAssertEqual(order, ["other chat", "fit"])
            }
        }

        private static func blockMainThread(until done: DispatchSemaphore) {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(done.wait(timeout: .now() + 30), .success, "The fit waited for the main thread")
        }

        func testSessionLinkSendThroughReadySwitchDeliversHandover() async throws {
            // The send's own accepted row owns the attempt and must not make the send reject itself
            // as stale or busy: the handover-carrying input delivers and the marker reaches .sending.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installLinkedSwitch(fixture)
                var starts = 0
                var firstInput: String?
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("link-send.json") }
                vm.test_providerSwitchStart = { _, user, _ in
                    await MainActor.run {
                        starts += 1
                        firstInput = user
                    }
                }
                let outcome = try await linkedSend(fixture, message: "carry me")
                guard case let .delivered(delivery) = outcome, delivery.deliveryState == .runStarted else {
                    return XCTFail("A send through a ready switch must deliver, got \(outcome)")
                }
                XCTAssertEqual(starts, 1, "The provider switch must drive exactly one start")
                XCTAssertTrue(firstInput?.contains("repoprompt_provider_handover") ?? false, "The carrying input must be prefixed with the handover")
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                }
            }
        }

        func testForceSwitchAdmissionClassifiesHardAndForceableCauses() async throws {
            // Every blocker the sheet can show is either integrity (hard, unforceable) or the
            // source session's own live state (forceable behind the confirmation).
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .clear)

                await AgentSessionActor.run {
                    session.isChangingExecutionLocation = true
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(
                    vm.providerSwitchTransitionAdmission(session),
                    .hard(AgentSessionLinkSendFailure.targetNotIdle.message),
                    "A worktree mutation in flight stays hard"
                )
                await AgentSessionActor.run {
                    session.isChangingExecutionLocation = false
                    session.pendingHandoff = .init(payload: "foreign-slot", createdAt: Date())
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(
                    vm.providerSwitchTransitionAdmission(session),
                    .hard(AgentSessionLinkSendFailure.targetBusy.message),
                    "A foreign pending-handoff slot stays hard"
                )
                let carrier = try switchCarrier()
                await AgentSessionActor.run {
                    session.pendingHandoff = .init(
                        payload: carrier, createdAt: Date(), providerSwitchDelivery: .ready
                    )
                    session.items.append(.user("intruder", sequenceIndex: session.nextSequenceIndex))
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .clear, "Another switch refreshes an older handover")
                await AgentSessionActor.run {
                    session.pendingHandoff = .init()
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .forceable(.running))
                await AgentSessionActor.run {
                    session.waitingPrompt = "answer?"
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .forceable(.waitingForInput))
                await AgentSessionActor.run {
                    session.waitingPrompt = nil
                    session.runState = .idle
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
            }
        }

        func testForceSwitchDeclinesPendingInteractionOnceAndStagesHandover() async throws {
            // A confirmed force declines the waiting approval through the ordinary cancel path
            // exactly once, then stages the normal ready handover.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.forceSwitchInteraction")
                    session.waitingPrompt = "answer?"
                    session.enqueuePendingApproval(AgentApprovalRequest(
                        requestID: .codex(.fixture(.int(1))),
                        method: "item/commandExecution/requestApproval",
                        kind: .commandExecution, threadID: "t", turnID: "t", itemID: "i"
                    ))
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                var saves = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    saves += 1
                    return fixture.rootURL.appendingPathComponent("forced.json")
                }
                var retirements = 0
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                if case .forceable(.waitingForInput) = vm.providerSwitchPreviewAdmission(preview) {} else {
                    return XCTFail("A pending approval must classify as forceable waiting-for-input")
                }
                let refused = await vm.applyProviderSwitch(preview.id)
                XCTAssertFalse(refused, "Without the explicit force confirmation the same state must refuse")
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertTrue(
                    forced,
                    "admission=\(vm.providerSwitchPreviewAdmission(preview)) selected=\(String(describing: preview.selected)) chosen=\(String(describing: preview.chosen?.mode)) failure=\(String(describing: preview.failure)) building=\(preview.building)"
                )
                XCTAssertEqual(saves, 1)
                XCTAssertEqual(retirements, 1)
                await AgentSessionActor.run {
                    XCTAssertNil(session.pendingApproval, "The approval is declined, never accepted")
                    XCTAssertNil(session.waitingPrompt)
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                    XCTAssertNotNil(session.pendingHandoff.payload)
                }
            }
        }

        func testForceSwitchRefusesBeforeDetachWhileRunOwnershipRemains() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let source = await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.unsettled")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return session.selectedAgent
                }
                vm.test_providerSwitchForceStop = { s in
                    s.runState = .cancelled
                    s.agentTask = nil
                }
                var retirements = 0
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let applied = await vm.applyProviderSwitch(id, force: true)
                XCTAssertFalse(applied)
                XCTAssertEqual(retirements, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, source)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                    XCTAssertNotNil(session.activeRunOwnership)
                    XCTAssertNil(session.activeComposerSubmitAttempt)
                    session.endCurrentRunAttempt(source: "test.cleanup")
                }
            }
        }

        func testForceSwitchStopsTheRunAndProceeds() async throws {
            // A live run is stopped through the ordinary local-Stop path before the handover.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.force")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-run.json") }
                var stops = 0
                vm.test_providerSwitchForceStop = { s in
                    await MainActor.run { stops += 1 }
                    s.runState = .cancelled
                    s.agentTask = nil
                    s.endCurrentRunAttempt(source: "test.force.settled")
                }
                vm.test_providerSwitchRetirement = { _ in }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .forceable(.running))
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertTrue(forced)
                XCTAssertEqual(stops, 1, "Forcing goes through the ordinary stop exactly once")
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                }
            }
        }

        func testForceSwitchStagesPayloadRenderedFromPostStopTranscript() async throws {
            // The staged handover must be projected after the managed stop, not from the
            // preview's pre-stop carriers: the stop's own transcript rows belong in it, and
            // the staged cutoff must reach them.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.force")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-post-stop.json") }
                var stopItemID: UUID?
                vm.test_providerSwitchForceStop = { s in
                    // Production shape: a settled .cancelled run, not .idle.
                    s.runState = .cancelled
                    s.agentTask = nil
                    s.endCurrentRunAttempt(source: "test.force.settled")
                    let marker = AgentChatItem.assistant("post-stop-marker-text", sequenceIndex: s.nextSequenceIndex)
                    await MainActor.run { stopItemID = marker.id }
                    s.appendItem(marker)
                }
                vm.test_providerSwitchRetirement = { _ in }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let preStopPayload = try XCTUnwrap(preview.chosen?.carrier.map { AgentProviderHandover.render($0) })
                XCTAssertFalse(preStopPayload.contains("post-stop-marker-text"))
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertTrue(forced)
                let expectedStopItemID = stopItemID
                try await AgentSessionActor.run {
                    let payload = try XCTUnwrap(session.pendingHandoff.payload)
                    XCTAssertNotEqual(payload, preStopPayload, "The preview's pre-stop carrier must never stage")
                    XCTAssertTrue(
                        payload.contains("post-stop-marker-text"),
                        "The staged carrier must be projected from the post-stop transcript"
                    )
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, expectedStopItemID, "The cutoff must reach the stop's own rows")
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                }
            }
        }

        func testForceSwitchRefusesWhenPostStopCarrierNoLongerFits() async throws {
            // A post-stop projection that outgrows the budget refuses before retirement:
            // source already stopped, Review surfaced, nothing staged, provider intact.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let provider = await AgentSessionActor.run {
                    let provider = session.selectedAgent
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.force")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return provider
                }
                var stops = 0
                var retirements = 0
                var saves = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    saves += 1
                    return fixture.rootURL.appendingPathComponent("unexpected-forced-save.json")
                }
                vm.test_providerSwitchForceStop = { s in
                    await MainActor.run { stops += 1 }
                    s.runState = .cancelled
                    s.agentTask = nil
                    s.endCurrentRunAttempt(source: "test.force.settled")
                    s.appendItem(.assistant(String(repeating: "x", count: AgentProviderHandover.maximumBytes + 1), sequenceIndex: s.nextSequenceIndex))
                }
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchTransitionAdmission(session), .forceable(.running))
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertFalse(forced)
                XCTAssertEqual(stops, 1, "The managed stop still ran before the refusal")
                XCTAssertEqual(retirements, 0, "A predictable fit refusal precedes irreversible retirement")
                XCTAssertEqual(
                    vm.providerSwitchPreview?.failure,
                    AgentSessionLinkSendFailure.providerHandoverNeedsReview.message,
                    "The refusal surfaces Review like the existing late path"
                )
                XCTAssertEqual(saves, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, provider)
                    XCTAssertNil(session.pendingHandoff.payload)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                }
            }
        }

        func testForceSwitchRebuildsOnceWhenRowsLandDuringRetirement() async throws {
            // Retirement writes no transcript rows itself, but a detached stop/provider tail can:
            // the apply must rebuild once against the now-final transcript instead of staging
            // the pre-retirement bytes.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.force")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-retire-drift.json") }
                vm.test_providerSwitchForceStop = { s in
                    s.runState = .cancelled
                    s.agentTask = nil
                    s.endCurrentRunAttempt(source: "test.force.settled")
                }
                var retireMarkerID: UUID?
                var retirements = 0
                vm.test_providerSwitchRetirement = { s in
                    let marker = AgentChatItem.assistant("retire-tail-marker-text", sequenceIndex: s.nextSequenceIndex)
                    s.appendItem(marker)
                    await MainActor.run {
                        retirements += 1
                        retireMarkerID = marker.id
                    }
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertTrue(forced)
                XCTAssertEqual(retirements, 1)
                let expectedMarkerID = retireMarkerID
                try await AgentSessionActor.run {
                    let payload = try XCTUnwrap(session.pendingHandoff.payload)
                    XCTAssertTrue(
                        payload.contains("retire-tail-marker-text"),
                        "Rows landing during retirement must reach the rebuilt carrier"
                    )
                    XCTAssertEqual(session.pendingHandoff.sourceItemID, expectedMarkerID)
                }
            }
        }

        func testForceSwitchRefusesWhenSourceStaysLiveAfterTheStop() async throws {
            // A still-live source after the managed stop has no settled transcript to hand
            // over; staging a carrier from it would repeat the in-flight-turn defect, so the
            // apply refuses to Review before any retirement.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let provider = await AgentSessionActor.run {
                    let provider = session.selectedAgent
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.force")
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return provider
                }
                var stops = 0
                var retirements = 0
                var saves = 0
                vm.test_setAgentSessionSaver { _, _, _ in
                    saves += 1
                    return fixture.rootURL.appendingPathComponent("unexpected-wedged-save.json")
                }
                vm.test_providerSwitchForceStop = { _ in
                    await MainActor.run { stops += 1 }
                    // Wedged provider: the stop hook leaves the source live, as a detached
                    // stop that never settled would.
                }
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertFalse(forced)
                XCTAssertEqual(stops, 1)
                XCTAssertEqual(retirements, 0, "Refusal precedes retirement; the detached stop is left to finish")
                XCTAssertEqual(
                    vm.providerSwitchPreview?.failure,
                    AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
                )
                XCTAssertEqual(saves, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, provider)
                    XCTAssertNil(session.pendingHandoff.payload)
                }
            }
        }

        func testForceSwitchRefusedOnHardBlocker() async throws {
            // Force only bypasses source liveness; a foreign handoff slot still refuses outright.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let provider = await AgentSessionActor.run {
                    let provider = session.selectedAgent
                    session.pendingHandoff = .init(payload: "foreign-slot", createdAt: Date())
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return provider
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertFalse(forced)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.selectedAgent, provider)
                    XCTAssertEqual(session.pendingHandoff.payload, "foreign-slot")
                }
            }
        }

        func testForceSwitchCompletesBeforeHeldRetirementIsReleased() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.installRunID(UUID())
                    session.beginRunAttempt(source: "test.forceSwitchInteraction")
                    session.waitingPrompt = "answer?"
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-deadline.json") }
                let deadline = SwitchGate()
                vm.test_providerSwitchDeadlineGates[.retirementTail] = { await deadline.wait() }
                defer { deadline.open() }
                let retirement = TestReleaseFence(name: "forced switch retirement")
                var retirementEntered = false
                var retirementFinished = false
                vm.test_providerSwitchRetirement = { _ in
                    await MainActor.run { retirementEntered = true }
                    await retirement.enterAndWait()
                    await MainActor.run { retirementFinished = true }
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(vm.providerSwitchPreviewAdmission(preview), .forceable(.waitingForInput))
                var applyFinished = false
                let apply = Task {
                    let result = await vm.applyProviderSwitch(preview.id, force: true)
                    applyFinished = true
                    return result
                }
                do {
                    try await AsyncTestWait.waitUntil("forced switch retirement entered", timeout: 2) { retirementEntered }
                    deadline.open()
                    try await AsyncTestWait.waitUntil("forced switch completes while retirement is held", timeout: 1) { applyFinished }
                    XCTAssertFalse(retirementFinished, "Outstanding retirement must remain running, not be cancelled to escape the wait")
                    XCTAssertNil(vm.providerSwitchMutation)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, .openCode)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertNotNil(session.pendingHandoff.payload)
                    }
                } catch {
                    retirement.release()
                    _ = await apply.value
                    throw error
                }
                retirement.release()
                let applied = await apply.value
                XCTAssertTrue(applied)
                try await AsyncTestWait.waitUntil("released retirement finishes", timeout: 2) { retirementFinished }
            }
        }

        func testOnlyKeyedSendFailuresDescribeKeyReuse() throws {
            let failures: [(AgentSessionLinkSendFailure, Bool)] = [
                (.targetBusy, true), (.persistenceIndeterminate, false), (.steerNotAccepted, true), (.steerUnconfirmed, false)
            ]
            for (failure, retryable) in failures {
                XCTAssertFalse(failure.message.contains("idempotency_key"))
                let response = AgentSessionLinkResponseRenderer.sendBlockedValue(failure, targetSessionID: UUID()).objectValue
                XCTAssertEqual(response?["retryable"], .bool(retryable))
                let detail = try XCTUnwrap(response?["detail"]?.stringValue)
                XCTAssertTrue(detail.contains(retryable ? "same idempotency_key" : "idempotency_key is spent"))
            }
            let sends: [(AgentSessionLinkSendFailure, String, String)] = [
                (.targetBusy, "target_busy", "The session could not start. The message was not delivered. You can send it again with the same idempotency_key."),
                (.persistenceIndeterminate, "persistence_indeterminate", "It is not clear whether the message was delivered. Check the session before trying again. This idempotency_key is spent.")
            ]
            for (failure, result, detail) in sends {
                let queued = AgentSessionLinkResponseRenderer.pendingSendResultValue(
                    .init(revision: UUID(), idempotencyKey: "key", outcome: .failed(failure), settledAt: Date()), targetSessionID: UUID()
                ).objectValue
                XCTAssertEqual(queued?["result"], .string(result))
                XCTAssertEqual(queued?["detail"], .string(detail))
            }
        }

        func testForceSwitchForeignHandoffStaysHardWhileSourceIsBusy() async throws {
            // Exercise the existing foreign-slot fixture with each independent live busy flag.
            // These are VM admission states, not evidence of a provider producing the overlap.
            for awaitingApproval in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (provider, handoff, approval) = await AgentSessionActor.run {
                        let provider = session.selectedAgent
                        session.pendingHandoff = .init(payload: "foreign-slot", createdAt: Date())
                        if awaitingApproval {
                            session.enqueuePendingApproval(AgentApprovalRequest(
                                requestID: .codex(.fixture(.int(1))),
                                method: "item/commandExecution/requestApproval",
                                kind: .commandExecution, threadID: "t", turnID: "t", itemID: "i"
                            ))
                        } else {
                            session.mcpFollowUpRunPending = true
                        }
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                        return (provider, session.pendingHandoff, session.pendingApproval)
                    }
                    var retirements = 0
                    var saves = 0
                    vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        return fixture.rootURL.appendingPathComponent("unexpected-forced-switch.json")
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let preview = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertFalse(preview.building)
                    XCTAssertNil(preview.failure)
                    let chosen = try XCTUnwrap(preview.chosen)
                    XCTAssertNil(chosen.unavailable)
                    XCTAssertEqual(vm.providerSwitchPreviewAdmission(preview), .hard(AgentSessionLinkSendFailure.targetBusy.message))
                    XCTAssertEqual(vm.providerSwitchPreviewBlocker(preview), "The session is busy or changing.")
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.pendingApproval, approval, "Admission must not resolve the pending approval")
                    }
                    let forced = await vm.applyProviderSwitch(preview.id, force: true)
                    XCTAssertFalse(forced, "Foreign handoff remains hard; awaitingApproval=\(awaitingApproval)")
                    XCTAssertEqual(retirements, 0)
                    XCTAssertEqual(saves, 0)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, provider)
                        XCTAssertEqual(session.pendingHandoff, handoff)
                        XCTAssertEqual(session.pendingApproval, approval, "Force refusal must neither approve nor clear the pending approval")
                        XCTAssertEqual(session.mcpFollowUpRunPending, !awaitingApproval)
                    }
                }
            }
        }

        func testForceSwitchLatchedCompactFailureStaysHard() async throws {
            // A settled compact failure is integrity state (failed required save / unconfirmed
            // delivery), not live work: no force affordance, and a worktree flag still outranks
            // any live-state classification.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.selfCompactState = AgentSelfCompactState(latest: .malformedRecovery())
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(
                    vm.providerSwitchTransitionAdmission(session),
                    .hard(AgentModeViewModel.SendBlocker.pendingSelfCompact.rawValue),
                    "A latched compact recovery is a persistence-integrity refusal"
                )
                await AgentSessionActor.run {
                    session.isChangingExecutionLocation = true
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertEqual(
                    vm.providerSwitchTransitionAdmission(session),
                    .hard(AgentSessionLinkSendFailure.targetNotIdle.message),
                    "The worktree guard must precede every live-state classification"
                )
            }
        }

        func testLiveSelfCompactStillBlocksSwitchWhateverAnEarlierSettlementSays() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let settledAt = Date(timeIntervalSinceNow: -100)
                let provider = await AgentSessionActor.run {
                    session.transcript = AgentTranscriptIO.buildTranscript(from: [
                        .init(timestamp: settledAt.addingTimeInterval(1), kind: .user, text: "next", sequenceIndex: 0),
                        .init(timestamp: settledAt.addingTimeInterval(2), kind: .assistant, text: "done", sequenceIndex: 1)
                    ], terminalState: .completed)
                    return session.selectedAgent.displayName
                }
                for phase in AgentSelfCompactAttempt.Phase.allCases {
                    await AgentSessionActor.run {
                        session.selfCompactState = .init(
                            active: .init(idempotencyKey: "live", note: "Keep going.", phase: phase),
                            latest: .malformedRecovery(at: settledAt)
                        )
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    }
                    let admission = vm.providerSwitchTransitionAdmission(session)
                    XCTAssertEqual(admission, .forceable(phase == .parked ? .parkedNote : .compaction), phase.rawValue)
                    XCTAssertFalse(admission.isAdmissible(forcing: false), phase.rawValue)
                    let reason = phase == .parked
                        ? "still has a compaction note for its next turn. Send it a message first." : "is still finishing a compaction."
                    XCTAssertEqual(admission.message(provider: provider), "\(provider) \(reason)", phase.rawValue)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selfCompactState.active?.note, "Keep going.", phase.rawValue)
                    }
                }
            }
        }

        func testForceSwitchDuringLiveSelfCompactRespectsAnUnresolvedEarlierSettlement() async throws {
            for unresolved in [true, false] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (provider, compact) = await AgentSessionActor.run {
                        let provider = session.selectedAgent
                        session.appendItem(.user("next", sequenceIndex: session.nextSequenceIndex))
                        session.appendItem(.assistant("done", sequenceIndex: session.nextSequenceIndex))
                        session.runState = .completed
                        session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
                        let compact = AgentSelfCompactState(
                            active: .init(idempotencyKey: "live", note: "Keep going."),
                            latest: .malformedRecovery(at: unresolved ? Date() : .distantPast)
                        )
                        session.selfCompactState = compact
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                        return (provider, compact)
                    }
                    var retirements = 0
                    vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                    vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-compact.json") }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                    let preview = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertEqual(
                        vm.providerSwitchPreviewAdmission(preview),
                        unresolved ? .hard(AgentModeViewModel.SendBlocker.pendingSelfCompact.rawValue) : .forceable(.compaction)
                    )
                    let unforced = await vm.applyProviderSwitch(preview.id)
                    XCTAssertFalse(unforced)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selfCompactState, compact, "An unconfirmed switch must not touch the live compaction")
                    }

                    let forced = await vm.applyProviderSwitch(preview.id, force: true)
                    XCTAssertEqual(forced, !unresolved)
                    XCTAssertEqual(retirements, unresolved ? 0 : 1)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, unresolved ? provider : .openCode)
                        if unresolved {
                            XCTAssertEqual(session.selfCompactState, compact, "A refused force must not touch the live compaction")
                        } else {
                            XCTAssertNil(session.selfCompactState.active)
                            XCTAssertEqual(session.selfCompactState.latest?.outcome, .cancelled)
                            XCTAssertEqual(session.selfCompactState.latest?.recoveryNote, "Keep going.")
                        }
                    }
                }
            }
        }

        func testForceSwitchWithdrawsQueuedWorkWithNoActiveRun() async throws {
            // Queued producers with no live run are withdrawn through the same claim-time path an
            // explicit Stop runs — nothing stays armed to dispatch under the new provider.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await AgentSessionActor.run {
                    session.mcpFollowUpRunPending = true
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("forced-queued.json") }
                vm.test_providerSwitchRetirement = { _ in }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(
                    vm.providerSwitchTransitionAdmission(session),
                    .forceable(.workInFlight),
                    "Queued work with no live run classifies as forceable"
                )
                let forced = await vm.applyProviderSwitch(preview.id, force: true)
                XCTAssertTrue(forced)
                await AgentSessionActor.run {
                    XCTAssertFalse(session.mcpFollowUpRunPending, "The armed follow-up is withdrawn, never replayed")
                    XCTAssertEqual(session.selectedAgent, .openCode)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                }
            }
        }

        func testLateClaudeResumeTransferWriteCannotReachDestinationProvider() async throws {
            // B2: a transfer whose teardown completes after the forced switch retired the source
            // provider must not write the old Claude providerSessionID — or a destination-stamped
            // cleanup handle — onto the new provider, and the latch must not wedge.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    session.providerSessionID = "old-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, controller: LateTransferFakeRuntime())
                    XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session))
                    session.selectedAgent = .openCode
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "old-claude-session")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testLateClaudeResumeTransferCannotWriteOntoSameFamilyDestination() async throws {
            // B2 epoch guard: a forced .claudeCode → .claudeCodeGLM switch rotates the runtime
            // context epoch, so a transfer stamped with the old epoch must not write the old
            // Claude session ref onto the same-family destination.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    session.providerSessionID = "old-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, controller: LateTransferFakeRuntime())
                    XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session))
                    session.selectedAgent = .claudeCodeGLM
                    coordinator.rotateClaudeRuntimeEpoch(for: session)
                    session.providerSessionID = "glm-session"
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "glm-session")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testLateClaudeResumeTransferCannotWriteOntoSwitchBackSession() async throws {
            // B2 epoch guard: Claude → Codex → Claude switch-back rotates the epoch twice, so
            // the stale transfer completing late must not overwrite the new Claude session ref.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    session.providerSessionID = "old-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, controller: LateTransferFakeRuntime())
                    session.selectedAgent = .codexExec
                    coordinator.rotateClaudeRuntimeEpoch(for: session)
                    session.selectedAgent = .claudeCode
                    coordinator.rotateClaudeRuntimeEpoch(for: session)
                    session.providerSessionID = "new-claude-session"
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "new-claude-session")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testOrdinaryClaudeResumeTransferStillWritesSessionIDUnderEpochGuard() async throws {
            // Positive control: an ordinary stop/detach on a Claude tab — no provider-context
            // clear, no epoch rotation — must still adopt the transferred session ref and
            // clear the latch.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    session.providerSessionID = "old-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, controller: LateTransferFakeRuntime())
                    XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session))
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "late-claude-ref")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testStaleDetachedEpochCannotWriteOntoSuccessorClaudeSession() async throws {
            // B2 ownership: the first detach captures E1 into its controller; after the forced
            // Claude → Codex switch and a switch-back, the successor cancel detaches with E2.
            // The FIRST teardown's late transfer registration must use its own E1 stamp —
            // it cannot inherit E2 — so its write is dropped while the second transfer
            // (stamped E2) still completes normally.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    let first = coordinator.test_makeDetachedClaudeController(
                        for: session,
                        controller: LateTransferFakeRuntime(sessionRefID: "first-ref")
                    )
                    session.selectedAgent = .codexExec
                    coordinator.rotateClaudeRuntimeEpoch(for: session)
                    session.selectedAgent = .claudeCode
                    coordinator.rotateClaudeRuntimeEpoch(for: session)
                    let second = coordinator.test_makeDetachedClaudeController(
                        for: session,
                        controller: LateTransferFakeRuntime(sessionRefID: "second-ref")
                    )
                    session.providerSessionID = "new-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, oldController: first)
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "new-claude-session")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                    coordinator.test_registerResumeTransfer(for: session, oldController: second)
                    await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    XCTAssertEqual(session.providerSessionID, "second-ref")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testClaudeResumeTransferRetiredMidAwaitDoesNotWedgeLatch() async throws {
            // B2 wedge: a transfer retired while its await is in flight on a non-Claude tab
            // must drain the retired latch so hasPendingResumeTransfer returns false.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let coordinator = vm.test_claudeCoordinator
                let runtime = LateTransferFakeRuntime()
                await runtime.setHoldTeardown(true)
                await onSessionActor {
                    session.selectedAgent = .claudeCode
                    session.providerSessionID = "old-claude-session"
                    coordinator.test_registerResumeTransfer(for: session, controller: runtime)
                    session.selectedAgent = .openCode
                    async let wait: Void = coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    await runtime.waitUntilTeardownStarted()
                    coordinator.invalidatePendingClaudeResumeTransfer(for: session)
                    await runtime.releaseTeardown()
                    await wait
                    XCTAssertEqual(session.providerSessionID, "old-claude-session")
                    XCTAssertFalse(coordinator.hasPendingResumeTransfer(for: session))
                }
            }
        }

        func testForceAffordanceNeverReachesOverseerOrMCP() async throws {
            // The force gesture lives only in the local sheet: a linked send during the same busy
            // state receives exactly today's retryable busy refusal, never a switch outcome.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let sessionID = try await AgentSessionActor.run {
                    session.runState = .running
                    return try XCTUnwrap(session.activeAgentSessionID)
                }
                let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(
                    tabID: session.tabID, sessionID: sessionID,
                    tabName: "Target", isWindowClosing: false
                ))
                let request = AgentSessionLinkSendRequest(
                    linkID: UUID(), linkGeneration: 1,
                    observerEndpoint: .init(
                        windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                        persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                    ),
                    observerDisplayName: "Lane", message: "hi", workflow: nil
                )
                let outcome = await onSessionActor {
                    await vm.test_linkExecution.agentSessionLinkPerformSend(
                        to: candidate, request: request,
                        liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                        commitAuthorization: { .committed }
                    )
                }
                guard case let .blocked(failure) = outcome else {
                    return XCTFail("A send during a forceable-busy state must stay refused, got \(outcome)")
                }
                XCTAssertEqual(failure, .targetNotIdle)
                XCTAssertTrue(failure.isRetryable, "The busy refusal stays retryable exactly as today")
            }
        }

        func testRestoredIdenticalNewestTurnsFallsBackToFullHistory() async throws {
            // The saved newest-turns carrier equals what the fresh budget renders as full history;
            // the hidden row must resolve to .history rather than a missing selection.
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                let payload = try await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                    let projection = try AgentProviderHandover.project(session.transcript)
                    let source = try AgentProviderHandover.Source(provider: "source", model: "source-model")
                    let budget = AgentProviderHandover.Budget(catalogWindow: nil, instructions: [], composedInput: "", isPreview: false)
                    let carrier = try XCTUnwrap(AgentProviderHandover.newestCompleteTurns(
                        projection, source: source, historyReference: nil, budget: budget
                    ))
                    let payload = AgentProviderHandover.render(carrier)
                    session.pendingHandoff = .init(
                        payload: payload, createdAt: Date(),
                        sourceItemID: session.items.last?.id, providerSwitchDelivery: .ready
                    )
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return payload
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                try await AsyncTestWait.waitUntil("identical restore settled") { vm.providerSwitchPreview?.building == false }
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(preview.choices.first { $0.mode == .newestTurns }?.hidden, true)
                XCTAssertNil(preview.choices.first { $0.mode == .history }?.unavailable)
                XCTAssertEqual(preview.selected, .history)
                XCTAssertEqual(preview.choices.first { $0.mode == .history }?.retainedPayload, payload)
            }
        }

        func testOrdinarySendArmingChangeReachesExistingPersistenceBoundary() async throws {
            for initiallyArmed in [false, true] {
                try await withFixture { fixture in
                    enum Fault: Error { case write }
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (rows, sessionID) = try await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.pendingCodexComputerUseActivation = initiallyArmed ? .init(id: UUID(), createdAt: Date()) : nil
                        XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                        return try (session.items.map(\.id), XCTUnwrap(session.activeAgentSessionID))
                    }
                    let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(tabID: session.tabID, sessionID: sessionID, tabName: "Target", isWindowClosing: false))
                    let observer = DomainAgentSessionLinkEndpointIdentity(windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1)
                    let request = AgentSessionLinkSendRequest(linkID: UUID(), linkGeneration: 1, observerEndpoint: observer, observerDisplayName: "Planning", message: "ordinary SEND", workflow: nil)
                    var saves = 0
                    var starts = 0
                    vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        if saves == 1 { throw Fault.write }
                        return fixture.rootURL.appendingPathComponent("ordinary-send-rollback.json")
                    }
                    let result = await onSessionActor {
                        await vm.test_linkExecution.agentSessionLinkPerformSend(to: candidate, request: request, liveness: {
                            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
                        }, commitAuthorization: {
                            session.pendingCodexComputerUseActivation = initiallyArmed ? nil : .init(id: UUID(), createdAt: Date())
                            return .committed
                        })
                    }
                    XCTAssertEqual(result, .blocked(.persistenceFailed), "Ordinary SEND must reach its existing save boundary, not the switch-only arming refusal")
                    XCTAssertGreaterThan(saves, 0)
                    XCTAssertEqual(starts, 0)
                    await AgentSessionActor.run {
                        XCTAssertNil(session.codexController)
                        XCTAssertEqual(session.items.map(\.id), rows)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testDeferredHydrationSubmissionCannotAdoptAReacquiredSameObjectWriter() async throws {
            for change in ["beforeTask", "duringRead", "retire"] {
                let whileReading = change == "duringRead"
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let (sessionID, writer) = try await AgentSessionActor.run { () -> (UUID, AgentSessionRuntimeStore.Writer) in
                        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
                        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                            workspaceID: fixture.workspace.id, sessionID: sessionID
                        ) else {
                            XCTFail("Fixture must own its writer")
                            throw CancellationError()
                        }
                        return (sessionID, writer)
                    }
                    let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                    var saved = try XCTUnwrap(loaded)
                    saved.agentKind = AgentProviderKind.openCode.rawValue
                    saved.agentModel = "unknown-window"
                    _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
                    fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                    let file = fixture.rootURL.appendingPathComponent("retained-input.txt")
                    try "retained input".write(to: file, atomically: true, encoding: .utf8)
                    let image = AgentFileAttachment(source: .localFile(path: file.path), title: "Retained")
                    let tagged = AgentTaggedFileAttachment(relativePath: file.path, displayName: "Retained")
                    let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Retained", template: "$ARGUMENTS")
                    await AgentSessionActor.run {
                        session.selectedAgent = .openCode
                        session.selectedModelRaw = "unknown-window"
                        session.pendingFileAttachments = [image]
                        session.pendingTaggedFileAttachments = [tagged]
                    }
                    vm.selectWorkflow(workflow)
                    try await AsyncTestWait.waitUntil("workflow applied before hydration") {
                        await AgentSessionActor.run { session.selectedWorkflow == workflow }
                    }
                    let (entered, release) = await AgentSessionActor.run {
                        session.hasLoadedPersistedState = false
                        return (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                    }
                    addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
                    let reads = ProviderSwitchScaleReads()
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                        guard id == sessionID else { return }
                        await reads.record(id)
                        await entered.finish(())
                        await release.value()
                    }
                    do {
                        var starts = 0
                        vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                        typealias Baseline = ([AgentChatItem], UInt64)
                        @AgentSessionActor func changeWriter() -> Baseline {
                            let binding = session.persistentSessionBindingIdentity
                            let members = writer.scope.sessions
                            if change == "retire" {
                                writer.scope.beginRetirement()
                                XCTAssertTrue(writer.ownsPersistentClaim)
                            } else {
                                writer.scope.replaceSessions(members.filter { $0.key != session.tabID })
                                writer.scope.replaceSessions(members)
                                XCTAssertFalse(writer.ownsPersistentClaim)
                            }
                            XCTAssertEqual(session.persistentSessionBindingIdentity, binding)
                            writer.scope.drafts.store(tabID: session.tabID, text: change == "retire" ? "" : "successor draft")
                            return (session.items, session.saveRequestGeneration)
                        }
                        let (deferred, items, saveGeneration) = try await onSessionActor {
                            var baseline: Baseline?
                            var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                            let immediate = await vm.submitUserTurn(
                                text: "old input", tabID: session.tabID,
                                scheduledProviderSwitchSubmission: { task in
                                    // This callback still owns the actor turn that scheduled the deferred send.
                                    pending = task
                                    if !whileReading { baseline = changeWriter() }
                                }
                            )
                            XCTAssertEqual(immediate, .submitted)
                            let deferred = try XCTUnwrap(pending)
                            if whileReading {
                                await entered.value()
                                baseline = changeWriter()
                            }
                            let (items, saveGeneration) = try XCTUnwrap(baseline)
                            release.finish(())
                            return (deferred, items, saveGeneration)
                        }
                        let result = await deferred.value
                        guard case .blocked = result else {
                            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                            return XCTFail("Old submission must refuse after reacquisition")
                        }
                        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                        let readIDs = await reads.snapshot()
                        XCTAssertEqual(readIDs, whileReading ? [sessionID] : [])
                        XCTAssertEqual(starts, 0)
                        await AgentSessionActor.run {
                            XCTAssertEqual(session.items, items)
                            XCTAssertEqual(vm.test_drafts.text(for: session.tabID), change == "retire" ? "old input" : "successor draft")
                            XCTAssertFalse(session.hasLoadedPersistedState, "The hydration runtime must also reject the original stale read")
                            XCTAssertEqual(session.pendingFileAttachments.map(\.id), [image.id])
                            XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.id), [tagged.id])
                            XCTAssertEqual(session.selectedWorkflow, workflow)
                            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                            if change != "retire" { XCTAssertEqual(session.saveRequestGeneration, saveGeneration) }
                        }
                    } catch {
                        await AgentSessionActor.run { release.finish(()) }
                        await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                        throw error
                    }
                }
            }
        }

        func testOrdinaryUnloadedSubmissionConsumesOnlyCapturedAttachmentsAndWorkflow() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                var saved = try XCTUnwrap(loaded)
                saved.agentKind = AgentProviderKind.openCode.rawValue
                saved.agentModel = "unknown-window"
                _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
                fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                let a = fixture.rootURL.appendingPathComponent("submitted.txt")
                let b = fixture.rootURL.appendingPathComponent("later.txt")
                try "submitted file content".write(to: a, atomically: true, encoding: .utf8)
                try "later file content".write(to: b, atomically: true, encoding: .utf8)
                let imageA = AgentFileAttachment(source: .localFile(path: a.path), title: "A")
                let imageB = AgentFileAttachment(source: .localFile(path: b.path), title: "B")
                let fileA = AgentTaggedFileAttachment(relativePath: a.path, displayName: "A")
                let fileB = AgentTaggedFileAttachment(relativePath: b.path, displayName: "B")
                let workflowA = AgentWorkflowDefinition(customID: UUID(), displayName: "W1", template: "W1 $ARGUMENTS")
                let workflowB = AgentWorkflowDefinition(customID: UUID(), displayName: "W2", template: "W2 $ARGUMENTS")
                await AgentSessionActor.run {
                    session.selectedAgent = .openCode
                    session.selectedModelRaw = "unknown-window"
                    session.pendingFileAttachments = [imageA]
                    session.pendingTaggedFileAttachments = [fileA]
                }
                vm.selectWorkflow(workflowA)
                try await AsyncTestWait.waitUntil("workflowA applied") {
                    await AgentSessionActor.run { session.selectedWorkflow == workflowA }
                }
                let (entered, release) = await AgentSessionActor.run {
                    session.hasLoadedPersistedState = false
                    return (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                addTeardownBlock { await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil) }
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    guard id == sessionID else { return }
                    await entered.finish(())
                    await release.value()
                }
                do {
                    var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                    var starts: [String] = []
                    vm.test_providerSwitchStart = { _, user, _ in await MainActor.run { starts.append(user) } }
                    let immediate = await vm.submitUserTurn(text: "submitted draft", tabID: session.tabID, scheduledProviderSwitchSubmission: { pending = $0 })
                    XCTAssertEqual(immediate, .submitted)
                    let deferred = try XCTUnwrap(pending)
                    await entered.value()
                    await AgentSessionActor.run {
                        session.pendingFileAttachments.append(imageB)
                        session.pendingTaggedFileAttachments.append(fileB)
                    }
                    vm.selectWorkflow(workflowB)
                    try await AsyncTestWait.waitUntil("workflowB applied") {
                        await AgentSessionActor.run { session.selectedWorkflow == workflowB }
                    }
                    await AgentSessionActor.run { release.finish(()) }
                    let result = await deferred.value
                    XCTAssertEqual(result, .submitted)
                    try await AsyncTestWait.waitUntil("ordinary hydrated input reaches owned start seam") { !starts.isEmpty }
                    try await AgentSessionActor.run {
                        let row = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
                        XCTAssertEqual(row.attachments.map(\.id), [imageA.id])
                        XCTAssertEqual(row.taggedFileAttachments.map(\.id), [fileA.id])
                        XCTAssertEqual(row.workflow, workflowA)
                        XCTAssertEqual(session.pendingFileAttachments.map(\.id), [imageB.id])
                        XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.id), [fileB.id])
                        XCTAssertEqual(session.selectedWorkflow, workflowB)
                    }
                    XCTAssertTrue(starts[0].contains("W1 submitted draft"))
                    XCTAssertFalse(starts[0].contains("W2 submitted draft"))
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                    throw error
                }
            }
        }

        func testFirstMessageAfterARestartRenewsAnUnconfirmedSwitchOrKeepsTheInput() async throws {
            for ingress in ["localDeferred", "localClaimed", "controlled"] {
                let controlled = ingress == "controlled"
                for savable in [true, false] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        // Initial hydration can schedule a save of the default effort. Finish it before
                        // replacing the file, while the live session still has no handover.
                        try await onSessionActor {
                            try await vm.test_persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.workspace.id).get()
                        }
                        let (sessionID, lastItemID) = try await AgentSessionActor.run {
                            try (
                                XCTUnwrap(session.activeAgentSessionID),
                                session.items.last?.id
                            )
                        }
                        let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                        var saved = try XCTUnwrap(loaded)
                        saved.agentKind = AgentProviderKind.openCode.rawValue
                        saved.agentModel = "unknown-window"
                        saved.pendingHandoffPayload = try switchCarrier()
                        saved.pendingHandoffCreatedAt = Date()
                        saved.pendingHandoffSourceItemID = lastItemID
                        saved.pendingHandoffProviderSwitchDelivery = .sending
                        saved.providerSessionID = "old-thread"
                        _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace, durability: .requireOwnCommit)
                        fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
                        await AgentSessionActor.run {
                            session.selectedAgent = .openCode
                            session.selectedModelRaw = "unknown-window"
                            session.hasLoadedPersistedState = false
                        }
                        vm.storeDraftText(for: session.tabID, "retained local draft")
                        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Retained workflow", template: "W $ARGUMENTS")
                        vm.selectWorkflow(workflow)
                        try await AsyncTestWait.waitUntil("retained workflow applied") {
                            await AgentSessionActor.run { session.selectedWorkflow == workflow }
                        }
                        var starts: [String?] = []
                        vm.test_providerSwitchStart = { outgoing, _, _ in
                            let thread = outgoing.providerSessionID
                            await MainActor.run { starts.append(thread) }
                        }
                        if !savable { vm.test_setAgentSessionSaver { _, _, _ in throw CocoaError(.fileWriteUnknown) } }
                        if controlled {
                            try await installControl(fixture)
                            do {
                                let result = try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "MCP retained request", allowStartingRun: true)
                                XCTAssertTrue(savable, "An agent must be told that its message did not start")
                                XCTAssertEqual(result, .startedRun)
                            } catch let MCPError.invalidParams(detail) {
                                XCTAssertFalse(savable, detail ?? "")
                                XCTAssertEqual(detail, AgentSessionLinkSendFailure.persistenceIndeterminate.message)
                            }
                        } else if ingress == "localClaimed" {
                            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session))
                            let result = await vm.submitUserTurnCreatingSessionIfNeeded(text: "retained local draft", target: target)
                            XCTAssertEqual(result, .submitted)
                        } else {
                            var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                            let scheduled = await vm.submitUserTurn(text: "retained local draft", tabID: session.tabID, scheduledProviderSwitchSubmission: { pending = $0 })
                            XCTAssertEqual(scheduled, .submitted)
                            let task = try XCTUnwrap(pending)
                            let result = await task.value
                            XCTAssertEqual(result, .submitted)
                        }
                        if savable {
                            try await AsyncTestWait.waitUntil("\(ingress) starts the new thread") { !starts.isEmpty }
                            XCTAssertEqual(starts, [nil], "\(ingress): one start, never on the old thread")
                            return
                        }
                        try await AsyncTestWait.waitUntil("\(ingress) withdraws the message") {
                            await AgentSessionActor.run {
                                session.activeComposerSubmitAttempt == nil && !session.items.contains { $0.kind == .user && $0.text != "Source user" }
                            }
                        }
                        XCTAssertEqual(starts, [])
                        let savedPayload = saved.pendingHandoffPayload
                        await AgentSessionActor.run {
                            XCTAssertFalse(session.items.contains { $0.kind == .user && ($0.text == "retained local draft" || $0.text == "MCP retained request") })
                            XCTAssertEqual(session.draftText, "retained local draft")
                            XCTAssertEqual(session.selectedWorkflow, workflow)
                            XCTAssertEqual(session.pendingHandoff.payload, savedPayload)
                            XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                            XCTAssertNil(session.activeComposerSubmitAttempt)
                        }
                    }
                }
            }
        }

        func testScheduledLocalAndControlledMCPArmingDriftRefusesBeforeAdmission() async throws {
            for controlled in [false, true] {
                for initiallyArmed in [false, true] {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                        XCTAssertTrue(vm.agentAvailabilityContext.codexAvailable)
                        let codexDefaultModel = vm.defaultModelRaw(for: .codexExec)
                        await AgentSessionActor.run {
                            session.selectedAgent = .codexExec
                            session.selectedModelRaw = codexDefaultModel
                        }
                        try await installSwitch(fixture)
                        vm.storeDraftText(for: session.tabID, "keep current draft")
                        let file = fixture.rootURL.appendingPathComponent("kept.txt")
                        try "keep attachment".write(to: file, atomically: true, encoding: .utf8)
                        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Kept workflow", template: "workflow $ARGUMENTS")
                        let (images, files, rows, slot, entered, release) = await AgentSessionActor.run {
                            session.pendingCodexComputerUseActivation = initiallyArmed ? .init(id: UUID(), createdAt: Date()) : nil
                            session.pendingFileAttachments = [.init(source: .localFile(path: file.path), title: "kept image")]
                            session.pendingTaggedFileAttachments = [.init(relativePath: file.path, displayName: "kept.txt")]
                            session.selectedWorkflow = workflow
                            vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                            return (
                                session.pendingFileAttachments,
                                session.pendingTaggedFileAttachments,
                                session.items.map(\.id),
                                session.pendingHandoff,
                                AgentSessionLinkStopSignal<Void>(),
                                AgentSessionLinkStopSignal<Void>()
                            )
                        }
                        do {
                            var didEnter = false
                            vm.test_beforeProviderSwitchScheduledAdmission = { _ in
                                didEnter = true
                                await entered.finish(())
                                await release.value()
                            }
                            var starts = 0
                            var saves = 0
                            vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                            vm.test_setAgentSessionSaver { _, _, _ in
                                saves += 1
                                return fixture.rootURL.appendingPathComponent("no-write.json")
                            }
                            if controlled {
                                let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                                let registration = await AgentRunSessionStore.register(sessionID: sessionID)
                                try await AgentSessionActor.run {
                                    session.mcpControlContext = try AgentModeViewModel.AgentMCPControlContext(
                                        sessionID: sessionID, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration,
                                        currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                                        originatingConnectionID: nil,
                                        interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
                                        suppressUserNotifications: true, forceAutoEditEnabled: false,
                                        autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: .explore, autoEditOverride: nil
                                    )
                                }
                                vm.test_setMCPControlledTabIDs([session.tabID])
                                var finished = false
                                let dispatch = Task {
                                    defer { finished = true }
                                    return try await vm.mcpDispatchInstruction(sessionID: sessionID, text: "MCP instruction", allowStartingRun: true, workflow: workflow)
                                }
                                defer { dispatch.cancel() }
                                try await AsyncTestWait.waitUntil("controlled MCP reaches the scheduled task gate or refuses") { didEnter || finished }
                                guard didEnter else {
                                    await AgentSessionActor.run { release.finish(()) }
                                    vm.test_beforeProviderSwitchScheduledAdmission = nil
                                    return XCTFail("Controlled MCP refused before its scheduled-ingress gate")
                                }
                                await entered.value()
                                await AgentSessionActor.run {
                                    session.pendingCodexComputerUseActivation = initiallyArmed ? nil : .init(id: UUID(), createdAt: Date())
                                    release.finish(())
                                }
                                do {
                                    _ = try await dispatch.value
                                    XCTFail("Controlled MCP must surface the preacceptance refusal")
                                } catch { XCTAssertTrue(String(describing: error).contains(AgentModeViewModel.staleComposerSubmitTargetMessage)) }
                            } else {
                                var task: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                                let scheduled = await vm.submitUserTurn(text: "local instruction", tabID: session.tabID, scheduledProviderSwitchSubmission: { task = $0 })
                                XCTAssertEqual(scheduled, .submitted, "The synchronous ingress means scheduled, not accepted")
                                let submission = try XCTUnwrap(task)
                                defer { submission.cancel() }
                                await entered.value()
                                await AgentSessionActor.run {
                                    session.pendingCodexComputerUseActivation = initiallyArmed ? nil : .init(id: UUID(), createdAt: Date())
                                    release.finish(())
                                }
                                let result = await submission.value
                                XCTAssertEqual(result, .blocked(message: AgentModeViewModel.staleComposerSubmitTargetMessage))
                            }
                            XCTAssertEqual(starts, 0)
                            XCTAssertEqual(saves, 0)
                            await AgentSessionActor.run {
                                XCTAssertEqual(session.items.map(\.id), rows)
                                XCTAssertEqual(session.draftText, "keep current draft")
                                XCTAssertEqual(session.selectedWorkflow, workflow)
                                XCTAssertEqual(session.pendingFileAttachments, images)
                                XCTAssertEqual(session.pendingTaggedFileAttachments, files)
                                XCTAssertEqual(session.pendingHandoff, slot)
                                XCTAssertNil(session.activeComposerSubmitAttempt)
                            }
                            vm.test_beforeProviderSwitchScheduledAdmission = nil
                        } catch {
                            await AgentSessionActor.run { release.finish(()) }
                            vm.test_beforeProviderSwitchScheduledAdmission = nil
                            throw error
                        }
                    }
                }
            }
        }

        func testPreviewRefreshRetainsGeneratedSummaryUnlessUserPicksHistory() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let initial = try XCTUnwrap(vm.providerSwitchPreview)
                let source = try XCTUnwrap(initial.source)
                let summary = AgentModeViewModel.ProviderSwitchGeneratedSummary(
                    text: "Generated summary", sourceRevision: initial.sourceRevision, cutoff: initial.cutoff,
                    sourceProvider: source.provider, sourceModel: source.model
                )
                for explicitPick in [false, true] {
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID, retainingSummary: summary)
                    let previous = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertEqual(previous.selected, .history)
                    XCTAssertNil(previous.explicitSelection)
                    XCTAssertNotNil(previous.generatedSummary, "Backend retention does not make Summary a fresh UI choice")
                    XCTAssertFalse(AgentProviderSwitchPreview.visibleChoices(previous.choices).contains { $0.mode == .summary })
                    vm.selectProviderSwitchChoice(.summary, previewID: previous.id)
                    XCTAssertEqual(vm.providerSwitchPreview?.selected, .history)
                    XCTAssertNil(vm.providerSwitchPreview?.explicitSelection, "A hidden summary cannot become an explicit pick")
                    if explicitPick { vm.selectProviderSwitchChoice(.history, previewID: previous.id) }
                    XCTAssertEqual(vm.providerSwitchPreview?.explicitSelection, explicitPick ? .history : nil)
                    await AgentSessionActor.run { session.draftText += " updated" }
                    vm.updateBindingsFromSession(session)
                    try await AsyncTestWait.waitUntil("retained summary refresh completes") {
                        vm.providerSwitchPreview?.id != previous.id && vm.providerSwitchPreview?.building == false
                    }
                    let refreshed = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertTrue(refreshed.updated)
                    XCTAssertEqual(refreshed.selected, .history)
                    XCTAssertEqual(refreshed.explicitSelection, explicitPick ? .history : nil)
                    XCTAssertNotNil(refreshed.generatedSummary)
                    let visible = AgentProviderSwitchPreview.visibleChoices(refreshed.choices)
                    XCTAssertFalse(visible.contains { $0.mode == .summary })
                    XCTAssertTrue(visible.allSatisfy { $0.mode == .history || $0.mode == .newestTurns })
                    XCTAssertTrue(visible.contains { $0.mode == refreshed.selected })
                }
            }
        }

        func testDiscardApplyAfterDraftDriftClearsOnlySlotWithoutRetirement() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                await AgentSessionActor.run { session.providerSessionID = "native-context-kept" }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                await AgentSessionActor.run { session.draftText = "draft changed without a preview refresh" }
                var retirements = 0
                vm.test_providerSwitchRetirement = { _ in await MainActor.run { retirements += 1 } }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("discard-drift.json") }
                let applied = await vm.applyProviderSwitch(preview.id, discard: true)
                XCTAssertTrue(applied)
                XCTAssertEqual(retirements, 0)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff, .init())
                    XCTAssertEqual(session.providerSessionID, "native-context-kept")
                    XCTAssertEqual(session.draftText, "draft changed without a preview refresh")
                }
            }
        }

        func testPreviewRefreshPreservesPickMadeWhileRefreshIsQueued() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture, padding: 1)
                await AgentSessionActor.run {
                    session.pendingHandoff.payload = session.pendingHandoff.payload?.replacingOccurrences(of: "mode=\"history\"", with: "mode=\"newest_turns\"")
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let original = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(original.selected, .newestTurns)
                let (entered, release) = await AgentSessionActor.run {
                    (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_beforeProviderSwitchPreviewRefresh = { _ in
                        await entered.finish(())
                        await release.value()
                    }
                    await AgentSessionActor.run { session.draftText = "changed draft" }
                    vm.updateBindingsFromSession(session)
                    await entered.value()
                    vm.selectProviderSwitchChoice(.history, previewID: original.id)
                    await AgentSessionActor.run { release.finish(()) }
                    try await AsyncTestWait.waitUntil("refreshed preview keeps live pick over retained mode") {
                        vm.providerSwitchPreview?.id != original.id && vm.providerSwitchPreview?.building == false
                    }
                    XCTAssertEqual(vm.providerSwitchPreview?.selected, .history)
                    let refreshedID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    vm.selectProviderSwitchChoice(.newestTurns, previewID: original.id)
                    XCTAssertEqual(vm.providerSwitchPreview?.id, refreshedID)
                    XCTAssertEqual(vm.providerSwitchPreview?.selected, .history, "A stale row click must not select in its successor")
                    vm.test_beforeProviderSwitchPreviewRefresh = nil
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    vm.test_beforeProviderSwitchPreviewRefresh = nil
                    throw error
                }
            }
        }

        func testDiscardIgnoresContentDriftButPreservesSlotAndLiveWorkGates() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let installedProbe = try XCTUnwrap(vm.providerSwitchExactOwnerProbe)
                defer { vm.providerSwitchExactOwnerProbe = installedProbe }
                vm.providerSwitchExactOwnerProbe = nil
                await AgentSessionActor.run { vm.test_runtimeHost.w25_refreshSnapshotCache(for: session) }
                XCTAssertNotNil(vm.providerSwitchDiscardBlocker(preview))
                vm.providerSwitchExactOwnerProbe = { _ in false }
                await AgentSessionActor.run { vm.test_runtimeHost.w25_refreshSnapshotCache(for: session) }
                XCTAssertNotNil(vm.providerSwitchDiscardBlocker(preview))
                vm.providerSwitchExactOwnerProbe = { candidate in candidate === session }
                await AgentSessionActor.run { vm.test_runtimeHost.w25_refreshSnapshotCache(for: session) }
                XCTAssertNil(vm.providerSwitchDiscardBlocker(preview))
                vm.providerSwitchExactOwnerProbe = installedProbe
                await AgentSessionActor.run { vm.test_runtimeHost.w25_refreshSnapshotCache(for: session) }
                await AgentSessionActor.run {
                    session.draftText = "draft changed after preview"
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertNil(vm.providerSwitchDiscardBlocker(preview))
                await AgentSessionActor.run {
                    session.runState = .running
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertNotNil(vm.providerSwitchDiscardBlocker(preview), "Discard cannot clear a live carrying attempt")
                await AgentSessionActor.run {
                    session.runState = .idle
                    session.pendingHandoff.payload = "successor slot"
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                XCTAssertNotNil(vm.providerSwitchDiscardBlocker(preview), "Discard must not clear a different slot")
            }
        }

        func testPreviewRefreshNeverAdoptsReboundOrReplacedChat() async throws {
            for origin in ["bindings", "queued-bindings", "queued-build"] {
                for replacement in [false, true] where origin != "bindings" || !replacement {
                    try await withFixture { fixture in
                        let vm = fixture.viewModel
                        let session = fixture.sourceSession
                        await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                        let original = try XCTUnwrap(vm.providerSwitchPreview)
                        let (refreshEntered, refreshRelease) = await AgentSessionActor.run {
                            (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                        }
                        do {
                            vm.test_beforeProviderSwitchPreviewRefresh = { _ in
                                await refreshEntered.finish(())
                                await refreshRelease.value()
                            }
                            if origin == "queued-bindings" {
                                await AgentSessionActor.run {
                                    session.appendItem(.assistant("same-chat content change", sequenceIndex: session.nextSequenceIndex))
                                }
                                vm.updateBindingsFromSession(session)
                                await refreshEntered.value()
                            } else if origin == "queued-build" {
                                let (buildEntered, buildRelease) = await AgentSessionActor.run {
                                    (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                                }
                                vm.test_afterProviderInputAugmentation = {
                                    await buildEntered.finish(())
                                    await buildRelease.value()
                                }
                                let build = Task { await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID) }
                                await buildEntered.value()
                                await AgentSessionActor.run {
                                    session.appendItem(.assistant("drift during read-only preview build", sequenceIndex: session.nextSequenceIndex))
                                }
                                vm.test_afterProviderInputAugmentation = nil
                                await AgentSessionActor.run { buildRelease.finish(()) }
                                _ = await build.value
                                await refreshEntered.value()
                            }
                            let captured = try XCTUnwrap(vm.providerSwitchPreview)
                            let successor: AgentTabSession
                            if replacement {
                                successor = await AgentSessionActor.run {
                                    let replacement = AgentTabSession(tabID: session.tabID)
                                    replacement.testInstallPersistentSessionBinding(sessionID: UUID())
                                    replacement.providerSessionID = "successor-native-context"
                                    return replacement
                                }
                                await vm.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: successor)
                            } else {
                                successor = session
                                await AgentSessionActor.run {
                                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                                    successor.providerSessionID = "successor-native-context"
                                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                                }
                            }
                            if origin == "bindings" { vm.updateBindingsFromSession(session) }
                            await AgentSessionActor.run { refreshRelease.finish(()) }
                            try await AsyncTestWait.waitUntil("captured refresh refuses identity loss") { vm.providerSwitchPreview?.building == false || vm.providerSwitchPreview?.id != captured.id }
                            XCTAssertEqual(vm.providerSwitchPreview?.id, captured.id)
                            XCTAssertEqual(vm.providerSwitchPreview?.binding, captured.binding)
                            if origin != "queued-build" { XCTAssertEqual(captured.id, original.id) }
                            XCTAssertNotNil(vm.providerSwitchPreviewBlocker(captured))
                            let applied = await vm.applyProviderSwitch(captured.id)
                            XCTAssertFalse(applied)
                            await AgentSessionActor.run {
                                XCTAssertEqual(successor.providerSessionID, "successor-native-context")
                                XCTAssertNil(successor.pendingHandoff.payload)
                                XCTAssertFalse(successor.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" })
                            }
                            vm.test_beforeProviderSwitchPreviewRefresh = nil
                            vm.test_afterProviderInputAugmentation = nil
                        } catch {
                            await AgentSessionActor.run { refreshRelease.finish(()) }
                            vm.test_beforeProviderSwitchPreviewRefresh = nil
                            vm.test_afterProviderInputAugmentation = nil
                            throw error
                        }
                    }
                }
            }
        }

        func testPreviewUsesDestinationImageRendering() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let draft = String(repeating: "current draft ", count: 1000)
                await AgentSessionActor.run {
                    session.selectedAgent = .codexExec
                    session.pendingFileAttachments = [.init(source: .localFile(path: fixture.rootURL.appendingPathComponent("image.png").path), title: "destination image")]
                }
                vm.storeDraftText(for: session.tabID, draft)
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let expected = AgentSessionProviderInputRuntime.renderProviderMessage(text: draft.trimmingCharacters(in: .whitespacesAndNewlines), attachments: preview.composition.images, agent: .openCode)
                let actual = await vm.augmentUserMessageForProviderSend(draft.trimmingCharacters(in: .whitespacesAndNewlines), attachments: preview.composition.images, agent: .openCode, session: session, ignoresPendingHandoff: true)
                XCTAssertEqual(actual, expected, "Explicit destination must win over the still-selected source")
                let sourceAgent = await AgentSessionActor.run { session.selectedAgent }
                XCTAssertNotEqual(actual, AgentSessionProviderInputRuntime.renderProviderMessage(text: draft.trimmingCharacters(in: .whitespacesAndNewlines), attachments: preview.composition.images, agent: sourceAgent))
                XCTAssertEqual(try XCTUnwrap(preview.budget).inputTokens, max(2048, AgentProviderHandover.estimate("\n\n" + expected)), accuracy: 0.000001)
                await AgentSessionActor.run {
                    XCTAssertEqual(session.draftText, draft)
                    XCTAssertNil(session.pendingHandoff.payload)
                }
            }
        }

        func testNativeComputerUseInterviewPreviewMatchesActualAdmittedSubmission() async throws {
            CodexComputerUseWorkflow.setEnabledForTesting(true)
            defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
            // Keep session/settings persistence outside the repository so preview and admission
            // compose the same file map while asynchronous filesystem discovery finishes.
            try await withFixture(computerUseReady: true, isolatedRepository: true) { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                fixture.window.promptManager.apiSettingsViewModel?.isCodexConnected = true
                let originalRows = await AgentSessionActor.run {
                    session.selectedAgent = .codexExec
                    session.selectedModelRaw = "unknown-window"
                    session.setItemsSilently([.user("earlier failed task", sequenceIndex: 0), .error("earlier failure", sequenceIndex: 1)], reason: .testOverride)
                    session.transcript = .empty
                    session.nextSequenceIndex = 2
                    session.runState = .failed
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return session.items.map(\.id)
                }
                vm.interviewFirst = true
                let draft = "/computer-use " + String(repeating: "current native task ", count: 1000)
                vm.storeDraftText(for: session.tabID, draft)
                let blockedResult = await vm.submitUserTurn(text: draft, tabID: session.tabID)
                XCTAssertEqual(blockedResult, .blocked(message: "Enable Computer Use in this tab before submitting /computer-use."))
                let selectedModel = await AgentSessionActor.run {
                    XCTAssertEqual(session.items.map(\.id), originalRows, "Parity must not bypass the existing native arming prerequisite")
                    session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    return session.selectedModelRaw
                }
                await vm.openProviderSwitchPreview(agent: .codexExec, model: selectedModel, tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertTrue(preview.composition.includesInterview)
                await AgentSessionActor.run {
                    XCTAssertFalse(session.items.contains { $0.kind == .assistant })
                }
                let inputTokens = try XCTUnwrap(preview.budget).inputTokens
                let payloadResult = await vm.providerSwitchPayload(preview.id, mode: .history)
                let payload = try XCTUnwrap(payloadResult)
                vm.cancelProviderSwitchPreview()
                // Install the ready carrier, then use the real local/native ingress and its one
                // admission. Only the final transport is replaced; expected text is not rebuilt.
                await AgentSessionActor.run {
                    session.pendingHandoff = .init(payload: payload, createdAt: Date(), sourceItemID: preview.cutoff, providerSwitchDelivery: .ready)
                    vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                }
                var dispatchedInitial: String?
                vm.test_providerSwitchStart = { _, _, initial in await MainActor.run { dispatchedInitial = initial } }
                vm.test_setAgentSessionSaver { _, _, _ in fixture.rootURL.appendingPathComponent("native-interview.json") }
                var pending: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
                let submitted = await vm.submitUserTurn(text: draft, tabID: session.tabID, scheduledProviderSwitchSubmission: { pending = $0 })
                XCTAssertEqual(submitted, .submitted)
                let admission = try XCTUnwrap(pending)
                let result = await admission.value
                XCTAssertEqual(result, .submitted)
                try await AsyncTestWait.waitUntil("native interview input reaches final transport seam") { dispatchedInitial != nil }
                let sent = try XCTUnwrap(dispatchedInitial)
                let prefix = payload + "\n\n"
                XCTAssertTrue(sent.hasPrefix(prefix))
                let admittedInput = String(sent.dropFirst(prefix.count))
                XCTAssertTrue(admittedInput.contains("<interview_first>"))
                XCTAssertEqual(admittedInput.components(separatedBy: "<computer_use_workflow>").count - 1, 1, "Native wrapping must not double-wrap Computer Use")
                XCTAssertGreaterThan(AgentProviderHandover.estimate("\n\n" + admittedInput), 2048)
                XCTAssertEqual(inputTokens, AgentProviderHandover.estimate("\n\n" + admittedInput), accuracy: 0.000001, "Preview must budget the actual ordinary/native admitted input, including Interview First")
                await AgentSessionActor.run {
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                    XCTAssertNil(session.codexController)
                }
            }
        }

        func testPreviewBudgetsComposedWorkflowAndRefreshesWorkflowOnlyDrift() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                vm.storeDraftText(for: session.tabID, "tiny")
                let instructions = await AgentSessionActor.run {
                    vm.test_linkExecution.providerSwitchInstructionStrings(session, destination: .openCode)
                }
                let rawBudget = AgentProviderHandover.Budget(catalogWindow: nil, instructions: instructions, composedInput: "tiny", isPreview: true)
                let historyBytes = Int((rawBudget.remainingCarrierTokens - 1000) * 4 / 1.05)
                XCTAssertGreaterThan(historyBytes, 0)
                let large = AgentWorkflowDefinition(customID: UUID(), displayName: "Large", template: String(repeating: "workflow ", count: 9000) + "$ARGUMENTS")
                await AgentSessionActor.run {
                    session.appendItem(.assistant(String(repeating: "h", count: max(0, historyBytes)), sequenceIndex: session.nextSequenceIndex))
                    session.selectedWorkflow = large
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                let full = try XCTUnwrap(preview.choices.first?.carrier)
                let budget = try XCTUnwrap(preview.budget)
                XCTAssertTrue(rawBudget.fits(full), "History is between raw-floor and composed-workflow allowances")
                XCTAssertFalse(budget.fits(full))
                XCTAssertGreaterThanOrEqual(budget.inputTokens, AgentProviderHandover.estimate(large.wrapUserText("tiny")))
                XCTAssertNotNil(preview.choices.first?.unavailable)
                XCTAssertNil(preview.selected)
                vm.cancelProviderSwitchPreview()
                let small = AgentWorkflowDefinition(customID: UUID(), displayName: "Small", template: "small $ARGUMENTS")
                let (entered, release) = await AgentSessionActor.run {
                    session.selectedWorkflow = small
                    return (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_afterProviderInputAugmentation = {
                        await entered.finish(())
                        await release.value()
                    }
                    let build = Task { await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID) }
                    await entered.value()
                    let staleID = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    await AgentSessionActor.run {
                        session.selectedWorkflow = large
                        session.userWorkflowSelectionMutationGeneration &+= 1
                    }
                    vm.test_afterProviderInputAugmentation = nil
                    await AgentSessionActor.run { release.finish(()) }
                    _ = await build.value
                    try await AsyncTestWait.waitUntil("workflow-only drift refreshes the same chat") { vm.providerSwitchPreview?.id != staleID && vm.providerSwitchPreview?.building == false }
                    let refreshed = try XCTUnwrap(vm.providerSwitchPreview)
                    XCTAssertTrue(refreshed.updated)
                    XCTAssertEqual(refreshed.composition.workflow, large)
                    XCTAssertEqual(refreshed.binding, preview.binding)
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(refreshed.budget).inputTokens, AgentProviderHandover.estimate(large.wrapUserText("tiny")))
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.draftText, "tiny")
                        XCTAssertEqual(session.selectedWorkflow, large)
                        XCTAssertNil(session.pendingHandoff.payload)
                    }
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    vm.test_afterProviderInputAugmentation = nil
                    throw error
                }
            }
        }

        func testSendComputerUseArmingDriftDuringAuthorizationRefusesBeforeAnyRow() async throws {
            for initiallyArmed in [false, true] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    await AgentSessionActor.run {
                        session.selectedAgent = .codexExec
                        session.selectedModelRaw = "unknown-window"
                    }
                    try await installSwitch(fixture)
                    let (endpoint, rows) = try await AgentSessionActor.run {
                        session.pendingCodexComputerUseActivation = initiallyArmed ? .init(id: UUID(), createdAt: Date()) : nil
                        return try (
                            XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID)),
                            session.items.map(\.id)
                        )
                    }
                    let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(tabID: session.tabID, sessionID: endpoint.sessionID, tabName: "Target", isWindowClosing: false))
                    let request = AgentSessionLinkSendRequest(
                        linkID: UUID(),
                        linkGeneration: 1,
                        observerEndpoint: endpoint,
                        observerDisplayName: "Observer",
                        message: "ordinary request",
                        workflow: nil
                    )
                    var starts = 0
                    var saves = 0
                    vm.test_providerSwitchStart = { _, _, _ in await MainActor.run { starts += 1 } }
                    vm.test_setAgentSessionSaver { _, _, _ in
                        saves += 1
                        return fixture.rootURL.appendingPathComponent("no-write.json")
                    }
                    let outcome = await onSessionActor {
                        await vm.test_linkExecution.agentSessionLinkPerformSend(
                            to: candidate,
                            request: request,
                            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                            commitAuthorization: {
                                session.pendingCodexComputerUseActivation = initiallyArmed ? nil : .init(id: UUID(), createdAt: Date())
                                return .committed
                            }
                        )
                    }
                    XCTAssertEqual(outcome, .blocked(.endpointPostReadiness))
                    XCTAssertEqual(starts, 0)
                    XCTAssertEqual(saves, 0)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.items.map(\.id), rows)
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertNil(session.activeComposerSubmitAttempt)
                    }
                }
            }
        }

        func testDeferredUserSaveResumesAfterSameOwnerRetirementDrift() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
                vm.test_setAgentSessionSaver { saved, workspace, _ in
                    try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
                }
                await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                let (entered, release) = await AgentSessionActor.run {
                    (AgentSessionLinkStopSignal<Void>(), AgentSessionLinkStopSignal<Void>())
                }
                do {
                    vm.test_providerSwitchRetirement = { _ in
                        entered.finish(())
                        await release.value()
                    }
                    let apply = Task { await vm.applyProviderSwitch(id) }
                    await entered.value()
                    vm.renameSession(tabID: session.tabID, to: "User title during retirement")
                    let (sourceAgent, requestedGeneration, deferred) = try await AgentSessionActor.run {
                        try (
                            session.selectedAgent,
                            session.saveRequestGeneration,
                            XCTUnwrap(session.saveDebounceTask)
                        )
                    }
                    await deferred.value // Exercise the actual scheduled save's mutation gate.
                    await AgentSessionActor.run {
                        session.appendItem(.user("later accepted input invalidates the captured history", sequenceIndex: session.nextSequenceIndex))
                        release.finish(())
                    }
                    let applied = await apply.value
                    XCTAssertFalse(applied)
                    XCTAssertNil(vm.providerSwitchMutation)
                    let resumedSave = await AgentSessionActor.run {
                        XCTAssertGreaterThan(session.saveRequestGeneration, requestedGeneration, "An existing user save deferred by this mutation must be resumed, not dropped")
                        return session.saveDebounceTask
                    }
                    await resumedSave?.value
                    let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                    XCTAssertEqual(loaded?.name, "User title during retirement")
                    XCTAssertNil(loaded?.pendingHandoffProviderSwitchDelivery)
                    await AgentSessionActor.run {
                        XCTAssertEqual(session.selectedAgent, sourceAgent)
                    }
                } catch {
                    await AgentSessionActor.run { release.finish(()) }
                    throw error
                }
            }
        }

        func testSwitchRetirementRechecksStopBindingAndExactOwnerWithoutOverwritingSuccessor() async throws {
            for drift in ["stop", "binding", "owner"] {
                try await withFixture { fixture in
                    let vm = fixture.viewModel
                    let session = fixture.sourceSession
                    let gate = await AgentSessionActor.run {
                        session.providerSessionID = "old-native"
                        return AgentSessionLinkStopSignal<Void>()
                    }
                    await vm.openProviderSwitchPreview(agent: .openCode, model: "destination", tabID: session.tabID)
                    let id = try XCTUnwrap(vm.providerSwitchPreview?.id)
                    do {
                        var retiring = false
                        var saves = 0
                        vm.test_providerSwitchRetirement = { _ in
                            await MainActor.run { retiring = true }
                            await gate.value()
                        }
                        vm.test_setAgentSessionSaver { _, _, _ in
                            saves += 1
                            return fixture.rootURL.appendingPathComponent("unexpected.json")
                        }
                        let apply = Task { await vm.applyProviderSwitch(id) }
                        try await AsyncTestWait.waitUntil("outgoing retirement gate") { retiring }
                        let successor = await AgentSessionActor.run {
                            let successor = AgentTabSession(tabID: session.tabID)
                            successor.selectedModelRaw = "successor-selection"
                            if drift == "stop" { session.stopState.invalidateScheduledStarts() }
                            else if drift == "binding" { session.testInstallPersistentSessionBinding(sessionID: UUID()) }
                            return successor
                        }
                        if drift == "owner" {
                            await vm.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: successor)
                        }
                        await AgentSessionActor.run { gate.finish(()) }
                        let applied = await apply.value
                        XCTAssertFalse(applied)
                        XCTAssertEqual(saves, 0)
                        await AgentSessionActor.run {
                            XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" })
                            XCTAssertNil(session.pendingHandoff.payload)
                            if drift == "owner" {
                                XCTAssertEqual(successor.selectedModelRaw, "successor-selection")
                            }
                        }
                        if drift == "owner" {
                            XCTAssertTrue(vm.sessions[session.tabID] === successor)
                        }
                    } catch {
                        await AgentSessionActor.run { gate.finish(()) }
                        throw error
                    }
                }
            }
        }

        func testIdenticalNewestTurnsRowIsHiddenButPayloadAndSelectionStayValid() async throws {
            try await withFixture { fixture in
                let vm = fixture.viewModel
                let session = fixture.sourceSession
                try await installSwitch(fixture)
                await vm.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: session.tabID)
                try await AsyncTestWait.waitUntil("short preview settled") { vm.providerSwitchPreview?.building == false }
                let preview = try XCTUnwrap(vm.providerSwitchPreview)
                XCTAssertEqual(preview.choices.count, 3)
                XCTAssertEqual(preview.choices.first(where: { $0.mode == .newestTurns })?.hidden, true)
                XCTAssertEqual(preview.selected, .history)
                let payload = await vm.providerSwitchPayload(preview.id, mode: .newestTurns)
                XCTAssertNotNil(payload)
            }
        }

        func testSwitchExactOwnerProbeUsesOrdinaryAndCustomComposition() async throws {
            for customFactory in [false, true] {
                try await withFixture(computerUseReady: customFactory) { fixture in
                    let probe = try XCTUnwrap(fixture.viewModel.providerSwitchExactOwnerProbe)
                    try await AgentSessionActor.run {
                        XCTAssertTrue(probe(fixture.sourceSession))
                        let replacement = AgentTabSession(tabID: fixture.sourceTabID)
                        try replacement.testInstallPersistentSessionBinding(sessionID: XCTUnwrap(fixture.sourceSession.activeAgentSessionID))
                        XCTAssertEqual(replacement.activeAgentSessionID, fixture.sourceSession.activeAgentSessionID)
                        XCTAssertFalse(probe(replacement))
                        XCTAssertFalse(probe(AgentTabSession(tabID: UUID())))
                    }
                }
            }
        }

        func testSavedHostCaptureRevalidatesTheCanonicalCarrierWithoutReplacingItsWriter() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CanonicalCarrier-\(UUID())")
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "carrier-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"), temporaryDirectory: directory.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                let manager = WindowStatesManager.shared
                let savedID = UUID()
                let tab = ComposeTabState(id: UUID(), name: "Saved carrier", activeAgentSessionID: savedID)
                var workspace = WorkspaceModel(name: "Saved carrier", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions"))
                workspace.composeTabs = [ComposeTabState()]
                workspace.stashedTabs = [StashedTab(tab: tab)]
                let url = try CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 101)
                let created = try await authority.create(workspace, fileURL: url)
                XCTAssertEqual(created.disposition, .applied)
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    .init(id: savedID, workspaceID: workspace.id, composeTabID: tab.id, name: "Saved carrier", items: []), for: workspace
                )
                manager.beginPreparedOversightPreparation(savedID)
                defer { manager.endPreparedOversightPreparation(savedID) }
                let linksHost = manager.agentSessionLinksHost
                let writer = try await linksHost.prepareSavedOversightTarget(savedID, isStillAuthorized: { true }).get()
                let (host, command) = try await AgentSessionActor.run {
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    let command = try writer.admitCommand().get()
                    return (host, command)
                }
                addTeardownBlock {
                    let drain = await AgentSessionActor.run {
                        let drain = host.beginRetirement()
                        drain.startIfNeeded()
                        return drain
                    }
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
                let capture = try await host.captureStartupResources(for: command)
                let valid = await capture.validate()
                XCTAssertTrue(valid)
                let workspaceID = workspace.id
                try await AgentSessionActor.run {
                    let intruder = AgentTabSession(tabID: tab.id)
                    intruder.testInstallPersistentSessionBinding(sessionID: savedID)
                    XCTAssertThrowsError(try host.scope.admit(session: intruder, expectedWorkspaceID: workspaceID))
                }
                var withdrawn = workspace
                withdrawn.stashedTabs = []
                let removal = try await authority.replaceWorking(withdrawn, fileURL: url, expectedWorkspaceRevision: nil)
                XCTAssertEqual(removal.disposition, .applied)
                let stale = await capture.validate()
                XCTAssertFalse(stale)
                let restored = try await authority.replaceWorking(workspace, fileURL: url, expectedWorkspaceRevision: nil)
                XCTAssertEqual(restored.disposition, .applied)
                let superseded = await capture.validate()
                XCTAssertFalse(superseded, "A stale capture cannot become current again through matching bytes")
                let current = try await host.captureStartupResources(for: command)
                let currentIsValid = await current.validate()
                XCTAssertTrue(currentIsValid)
                let outcome = await onSessionActor {
                    XCTAssertNil(writer.session.activeRunOwnership)
                    XCTAssertTrue(host.scope.sessions[tab.id] === writer.session)
                    let drain = host.beginRetirement()
                    drain.startIfNeeded()
                    return await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
                XCTAssertEqual(outcome, .released)
            }
        }

        private struct CanonicalWindowHostFixture {
            let directory: URL
            let runtime: MCPDomainRuntime
            let window: WindowState
            let workspace: WorkspaceModel
            let secondaryWorkspace: WorkspaceModel
            let host: AgentSessionRuntimeHost
            let sourceTabID: UUID
            let sourceSession: AgentTabSession
            let provider: AgentSessionLinkCapturingACPProvider
            let responseGate: AgentSessionLinkACPResponseGate
        }

        private func activateCanonicalHandoffWorkspace(_ workspace: WorkspaceModel, in window: WindowState) async throws {
            let manager = window.workspaceManager
            try await AsyncTestWait.waitUntil("project the canonical handoff workspace") {
                manager.workspace(withID: workspace.id) != nil
            }
            let result = await manager.requestWorkspaceSwitch(to: workspace, reason: "canonicalHandoffWitness", silent: true)
            XCTAssertTrue(result.didSwitch, "Production workspace switch must complete")
            let adopted = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            XCTAssertTrue(adopted, "Canonical window must adopt the independent runtime host")
            let runtimeHost = window.agentModeViewModel.runtimeHost
            await AgentSessionActor.run {
                XCTAssertEqual(runtimeHost.route.identity.kind, .independent)
                XCTAssertEqual(runtimeHost.workspaceActivation?.key.owner.workspaceID, workspace.id)
            }
        }

        private func routeCanonicalScriptedACPProvider(_ session: AgentTabSession) async throws {
            let (runID, controller) = try await AgentSessionActor.run {
                try (XCTUnwrap(session.runID), XCTUnwrap(session.acpController))
            }
            let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
            let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
            var captured: MCPRunRoutingCleanupReceipt?
            try await AsyncTestWait.waitUntil("canonical ACP controller routing receipt") {
                captured = appHost.test_originatingRoutingCleanupReceipt()
                return captured != nil
            }
            let receipt = try XCTUnwrap(captured)
            let generation = try XCTUnwrap(receipt.routingWaitGeneration)
            await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
        }

        private func makeCanonicalWindowHostFixture(
            assistantReply: String = "Canonical host summary reply."
        ) async throws -> CanonicalWindowHostFixture {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CanonicalHandoffHost-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "canonical-handoff-\(UUID().uuidString)", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            addTeardownBlock { @MainActor in
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            }
            let transport = MCPService(
                controller: ServerController(), hostBootstrapOperation: {},
                controllerStartOperation: {}, controllerFullShutdownOperation: {}
            )
            addTeardownBlock { await transport.fullShutdown() }
            let gate = try AgentSessionLinkACPResponseGate(directory: directory)
            addTeardownBlock { gate.release() }
            let script = try AgentSessionLinkACPServerScript.write(to: directory)
            let provider = AgentSessionLinkCapturingACPProvider(
                providerID: .openCode,
                commandPath: script.path,
                environment: [
                    "ACP_HOLD_METHOD": "session/prompt",
                    "ACP_RESPONSE_GATE": gate.path,
                    "ACP_ASSISTANT_TEXT_ON_PROMPT": assistantReply
                ]
            )
            provider.usesDefaultNormalizer = true
            let providerResources = AgentRunProviderComposition(
                headless: { _, _ in preconditionFailure("Canonical handoff fixture only launches ACP") },
                acp: { _, _ in provider },
                controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
            )
            let sourceTabID = UUID()
            let sourceSessionID = UUID()
            let sourceTab = ComposeTabState(id: sourceTabID, name: "Canonical Source", activeAgentSessionID: sourceSessionID)
            var workspace = WorkspaceModel(
                name: "Canonical Handoff A",
                repoPaths: [],
                customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
            )
            workspace.composeTabs = [sourceTab]
            workspace.activeComposeTabID = sourceTabID
            var secondaryWorkspace = WorkspaceModel(
                name: "Canonical Handoff B",
                repoPaths: [],
                customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
            )
            let secondaryTab = ComposeTabState(name: "Secondary")
            secondaryWorkspace.composeTabs = [secondaryTab]
            secondaryWorkspace.activeComposeTabID = secondaryTab.id
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            for candidate in [workspace, secondaryWorkspace] {
                let created = try await authority.create(
                    candidate,
                    fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: candidate)
                )
                XCTAssertEqual(created.disposition, .applied)
            }
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                .init(
                    id: sourceSessionID,
                    workspaceID: workspace.id,
                    composeTabID: sourceTabID,
                    name: "Canonical Source",
                    items: [
                        AgentChatItemPersist(from: .user("Source user prompt", sequenceIndex: 0)),
                        AgentChatItemPersist(from: .assistant("Source assistant reply", sequenceIndex: 1))
                    ],
                    agentKind: AgentProviderKind.openCode.rawValue
                ),
                for: workspace
            )
            let window = WindowState(
                domainRuntime: runtime,
                visibleAgentProviderResources: providerResources,
                mcpTransport: transport
            )
            window.apiSettingsViewModel.isOpenCodeConnected = true
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                let activeHost = window.agentModeViewModel.runtimeHost
                if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                    WindowStatesManager.shared.unregisterWindowState(window)
                    await window.tearDown()
                }
                let drain = await AgentSessionActor.run { () -> AgentSessionHostDrainRuntime? in
                    guard activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims else {
                        return nil
                    }
                    return activeHost.beginFinalShutdown()
                }
                if let drain {
                    _ = await AgentSessionHostDrainRuntime.shutdown([drain])
                }
            }
            try await activateCanonicalHandoffWorkspace(workspace, in: window)
            let host = window.agentModeViewModel.runtimeHost
            addTeardownBlock {
                let drain = await AgentSessionActor.run { () -> AgentSessionHostDrainRuntime? in
                    guard !host.scope.hasReleasedWriterClaims else { return nil }
                    return host.beginFinalShutdown()
                }
                if let drain {
                    _ = await AgentSessionHostDrainRuntime.shutdown([drain])
                }
            }
            let vm = window.agentModeViewModel
            try await AsyncTestWait.waitUntil("select the saved canonical tab") { vm.currentTabID == sourceTabID }
            let sourceSession = await vm.ensureSessionReady(tabID: sourceTabID)
            await AgentSessionActor.run {
                XCTAssertEqual(sourceSession.activeAgentSessionID, sourceSessionID)
                XCTAssertTrue(sourceSession.hasLoadedPersistedState)
                XCTAssertEqual(sourceSession.items.count, 2)
                sourceSession.selectedAgent = .openCode
                sourceSession.oversight.autoWakeOnUpdates = false
                host.w25_refreshSnapshotCache(for: sourceSession)
            }
            vm.setAgentModeActive(true)
            try await AsyncTestWait.waitUntil("canonical source session publishes submit target") {
                vm.makeComposerSubmitTarget(tabID: sourceTabID, session: sourceSession) != nil
            }
            return .init(
                directory: directory,
                runtime: runtime,
                window: window,
                workspace: workspace,
                secondaryWorkspace: secondaryWorkspace,
                host: host,
                sourceTabID: sourceTabID,
                sourceSession: sourceSession,
                provider: provider,
                responseGate: gate
            )
        }

        func testCanonicalHostProviderSwitchExactOwnerProbeAndApplyDiscard() async throws {
            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession

            // Exercises the canonical WindowStateComposition exact-owner probe (not the #if DEBUG legacy branch).
            let probe = try XCTUnwrap(vm.providerSwitchExactOwnerProbe)
            try await AgentSessionActor.run {
                XCTAssertEqual(fixture.host.route.identity.kind, .independent)
                XCTAssertTrue(fixture.host.workspaceActivation?.owns(scope: fixture.host.scope, route: fixture.host.route) == true)
                XCTAssertTrue(probe(session))
                let replacement = AgentTabSession(tabID: fixture.sourceTabID)
                try replacement.testInstallPersistentSessionBinding(sessionID: XCTUnwrap(session.activeAgentSessionID))
                XCTAssertFalse(probe(replacement), "Canonical exact-owner probe must reject a same-ID replacement session")
                XCTAssertFalse(probe(AgentTabSession(tabID: UUID())))
            }

            await vm.openProviderSwitchPreview(agent: .openCode, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            XCTAssertFalse(preview.building)
            XCTAssertNil(preview.failure, "Preview failure: \(preview.failure ?? "nil")")
            XCTAssertNotNil(preview.chosen, "Preview selected: \(String(describing: preview.selected)), choices: \(preview.choices.map { "\($0.mode):unavailable=\($0.unavailable ?? "nil"):hidden=\($0.hidden)" })")
            XCTAssertTrue(vm.providerSwitchPreviewAdmission(preview).isAdmissible(forcing: false), "Preview admission: \(vm.providerSwitchPreviewAdmission(preview))")
            XCTAssertNotNil(vm.makeComposerSubmitTarget(tabID: session.tabID, session: session), "Submit target nil")
            let applied = await vm.applyProviderSwitch(preview.id)
            XCTAssertTrue(applied, "Canonical host must apply provider switch through its independent writer")
            await AgentSessionActor.run {
                XCTAssertEqual(session.selectedModelRaw, "destination-model")
                XCTAssertNotNil(session.pendingHandoff.payload)
            }

            let discarded = await vm.discardProviderSwitchHandover(tabID: session.tabID)
            XCTAssertTrue(discarded, "Canonical host must discard pending provider switch through its independent writer")
            await AgentSessionActor.run {
                XCTAssertNil(session.pendingHandoff.payload)
            }
        }

        func testCanonicalHostHandoffPersistsBeforeInheritanceAndRetriesFailedFirstSave() async throws {
            enum ExpectedCanonicalSaveFailure: Error { case failed }

            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let (cutoffItemID, sourceSessionID, sourceAgent, sourceModelRaw, sourceReasoningEffortRaw, parentEndpoint, originalSaver) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(fixture.sourceSession.items.last?.id),
                    fixture.sourceSession.activeAgentSessionID,
                    fixture.sourceSession.selectedAgent,
                    fixture.sourceSession.selectedModelRaw,
                    fixture.sourceSession.selectedReasoningEffortRaw,
                    XCTUnwrap(fixture.host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: fixture.sourceTabID)),
                    fixture.host.scope.persistence.saver
                )
            }
            var events: [String] = []
            do {
                // 1. Failed first save on the canonical independent host retains blocked destination until explicit retry.
                await AgentSessionActor.run {
                    fixture.host.scope.persistence.saver = { _, _, _ in
                        throw ExpectedCanonicalSaveFailure.failed
                    }
                }
                var inheritanceCalled = false
                vm.test_setAgentSessionLinkInheritanceHandler { _, _ in
                    inheritanceCalled = true
                    return .empty
                }
                var partialFailure: SessionAdminPartialForkError?
                do {
                    _ = try await vm.prepareHandoffToNewTab(
                        upToItemID: cutoffItemID,
                        destinationAgent: sourceAgent,
                        destinationModelRaw: sourceModelRaw,
                        destinationReasoningEffortRaw: sourceReasoningEffortRaw
                    )
                    XCTFail("Failed first save must not complete canonical Handoff")
                } catch let failure as SessionAdminPartialForkError {
                    partialFailure = failure
                }
                let failure = try XCTUnwrap(partialFailure)
                XCTAssertEqual(failure.code, "persist_failed")
                XCTAssertFalse(inheritanceCalled)
                let failedDestination = try await AgentSessionActor.run {
                    try XCTUnwrap(fixture.host.scope.sessions.values.first {
                        $0.activeAgentSessionID == failure.sessionID
                    })
                }
                let capturedRetry = await vm.captureSessionCreationRetry(for: failedDestination)
                let retry = try XCTUnwrap(capturedRetry)
                await AgentSessionActor.run {
                    fixture.host.scope.persistence.saver = originalSaver
                }
                let retried = await vm.retrySessionInitialSave(retry)
                XCTAssertTrue(retried, "Explicit retry on canonical host must complete first durable save")
                await AgentSessionActor.run {
                    XCTAssertEqual(
                        failedDestination.qualifiedRestorationReadiness,
                        .authoritative(retry.bindingToken, .freshBindingDurablyCreated)
                    )
                    // 2. Normal canonical Handoff persists before inheritance and activates the new child tab.
                    fixture.host.scope.persistence.saver = { payload, workspace, count in
                        if payload.id != sourceSessionID {
                            await MainActor.run {
                                XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, fixture.sourceTabID)
                                events.append("save")
                            }
                        }
                        return try await originalSaver(payload, workspace, count)
                    }
                }
                vm.test_setAgentSessionLinkInheritanceHandler { parent, child in
                    XCTAssertEqual(parent, parentEndpoint)
                    XCTAssertNotEqual(child, parent)
                    XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, fixture.sourceTabID)
                    events.append("inherit")
                    return .empty
                }
                let destinationTabID = try await vm.prepareHandoffToNewTab(
                    upToItemID: cutoffItemID,
                    destinationAgent: sourceAgent,
                    destinationModelRaw: sourceModelRaw,
                    destinationReasoningEffortRaw: sourceReasoningEffortRaw
                )
                XCTAssertEqual(events, ["save", "inherit"])
                XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, destinationTabID)
                await AgentSessionActor.run {
                    XCTAssertNotNil(fixture.host.scope.sessions[destinationTabID])
                    XCTAssertEqual(fixture.host.route.identity.kind, .independent)
                    fixture.host.scope.persistence.saver = originalSaver
                }
            } catch {
                await AgentSessionActor.run {
                    fixture.host.scope.persistence.saver = originalSaver
                }
                throw error
            }
        }

        func testCanonicalHostSummaryGenerationWithoutDebugShortcutSettlesAcrossPresenterSwitch() async throws {
            let reply = "Canonical runtime summary completed without presenter."
            let fixture = try await makeCanonicalWindowHostFixture(assistantReply: reply)
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession

            // Explicitly prove zero DEBUG summary shortcuts are installed.
            XCTAssertNil(vm.test_providerSwitchGeneration)
            XCTAssertNil(vm.test_providerSwitchGenerationStart)

            await vm.openProviderSwitchPreview(agent: .codexExec, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            XCTAssertFalse(preview.building)
            XCTAssertNil(preview.failure, "Summary preview failure: \(preview.failure ?? "nil")")
            XCTAssertNotNil(preview.wordLimit, "Summary preview wordLimit nil; choices: \(preview.choices.map { "\($0.mode):unavailable=\($0.unavailable ?? "nil")" })")
            XCTAssertNil(vm.providerSwitchPreviewBlocker(preview), "Summary preview blocker: \(vm.providerSwitchPreviewBlocker(preview) ?? "nil")")
            let previewID = preview.id
            let generationTask = Task { @MainActor in
                await vm.generateProviderSwitchHandover(previewID)
            }
            try await AsyncTestWait.waitUntil("canonical summary launches scripted ACP provider") {
                await AgentSessionActor.run {
                    session.agentTask != nil && session.acpController != nil && session.runID != nil
                }
            }
            let producer = try await AgentSessionActor.run { try XCTUnwrap(session.agentTask) }
            try await routeCanonicalScriptedACPProvider(session)
            try await fixture.responseGate.waitUntilEntered()
            await generationTask.value

            // Switch the window to workspace B while generation is held in flight: zero presenter on A.
            try await activateCanonicalHandoffWorkspace(fixture.secondaryWorkspace, in: fixture.window)
            XCTAssertFalse(vm.runtimeHost === fixture.host)
            await AgentSessionActor.run {
                XCTAssertFalse(fixture.host.scope.presentation.hasPresenter(for: session))
            }
            XCTAssertNil(vm.providerSwitchPreview, "Replacing the presenter must clear the outgoing preview")

            // Release the scripted ACP turn and wait for canonical runtime settlement with no presenter.
            fixture.responseGate.release()
            await producer.value
            let promptedCount = fixture.provider.promptedMessages.count
            let settledText = await AgentSessionActor.run { () -> String? in
                let summaryReceipt = fixture.host.scope.handoff.providerSwitchSummary(for: session)
                guard case let .generated(settledText, _)? = summaryReceipt?.outcome else {
                    let terminal = session.lastTerminalCommitRevision?.terminalState.rawValue ?? "nil"
                    let itemsSummary = session.items.map { "\($0.kind.rawValue):\($0.text.prefix(40))" }
                    XCTFail("Expected canonical Summary outcome on detached host. receipt=\(String(describing: summaryReceipt)) terminal=\(terminal) model=\(session.selectedModelRaw) prompted=\(promptedCount) items=\(itemsSummary)")
                    return nil
                }
                return settledText
            }
            guard let settledText else { return }
            XCTAssertEqual(settledText, reply)
            XCTAssertNil(vm.providerSwitchPreview, "Workspace B presenter must not receive workspace A's settled preview")
            XCTAssertEqual(promptedCount, 1)

            // Switch back to workspace A and reopen preview: completed summary is immediately reused.
            try await activateCanonicalHandoffWorkspace(fixture.workspace, in: fixture.window)
            XCTAssertTrue(vm.runtimeHost === fixture.host, "Returning to workspace A must reattach the retained canonical host")
            await vm.openProviderSwitchPreview(agent: .codexExec, model: "destination-model", tabID: session.tabID)
            let reopened = try XCTUnwrap(vm.providerSwitchPreview)
            XCTAssertFalse(reopened.building)
            XCTAssertEqual(reopened.generatedSummary?.text, reply)
        }

        /// Defect #5 (#1877): Once `detachProviderForSwitch` has torn down the source provider on a
        /// canonical host, switching the presenter window to Workspace B must NOT abort
        /// `commitProviderSwitch` on retained Host A, and `providerSwitchBlocksSave` must stay active
        /// across detach until commit stages.
        func testCanonicalHostApplyProviderSwitchCommitsAcrossPostDetachPresenterSwitchAndBlocksSaveDuringDetach() async throws {
            try await assertCanonicalProviderSwitchAfterPresenterMoves(refuseSave: false)
        }

        func testCanonicalHostApplyProviderSwitchReportsDetachedSaveFailureOnOrigin() async throws {
            try await assertCanonicalProviderSwitchAfterPresenterMoves(refuseSave: true)
        }

        private func assertCanonicalProviderSwitchAfterPresenterMoves(refuseSave: Bool) async throws {
            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession
            let (sourceModel, sourceHandoff, releaseRetirement, originalSaver) = await AgentSessionActor.run {
                (
                    session.selectedModelRaw,
                    session.pendingHandoff,
                    AgentSessionLinkStopSignal<Void>(),
                    fixture.host.scope.persistence.saver
                )
            }

            await vm.openProviderSwitchPreview(agent: .openCode, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            XCTAssertFalse(preview.building)
            XCTAssertNil(preview.failure)

            var enteredRetirement = false
            var saveCountDuringDetach = 0
            var inDetachWindow = false
            await AgentSessionActor.run {
                fixture.host.scope.persistence.saver = { payload, workspace, count in
                    await MainActor.run {
                        if inDetachWindow { saveCountDuringDetach += 1 }
                    }
                    return try await originalSaver(payload, workspace, count)
                }
            }
            do {
                vm.test_providerSwitchRetirement = { _ in
                    await MainActor.run { enteredRetirement = true }
                    await releaseRetirement.value()
                }
                if refuseSave {
                    vm.test_providerSwitchBeforeSave = { $0.isInstallingHandoffWorktreeBindings = true }
                }

                let applyTask = Task { @MainActor in
                    await vm.applyProviderSwitch(preview.id)
                }
                defer { applyTask.cancel() }
                try await AsyncTestWait.waitUntil("the original host begins provider retirement") { enteredRetirement }

                // During detach, save must be blocked on Host A.
                inDetachWindow = true
                await onSessionActor {
                    XCTAssertTrue(fixture.host.scope.handoff.providerSwitchBlocksSave(for: session))
                    session.isDirty = true
                    fixture.host.scope.persistence.scheduleSave(for: session)
                    await fixture.host.scope.persistence.flushSave(for: session.tabID)
                }
                XCTAssertEqual(saveCountDuringDetach, 0, "providerSwitchBlocksSave must prevent saves during detach")
                inDetachWindow = false

                // Switch presenter window A -> B while retirement is suspended.
                try await activateCanonicalHandoffWorkspace(fixture.secondaryWorkspace, in: fixture.window)
                XCTAssertFalse(vm.runtimeHost === fixture.host)
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, fixture.secondaryWorkspace.id)
                XCTAssertNil(vm.providerSwitchPreview)

                // Release retirement: post-detach commit must complete on retained Host A without
                // requiring Workspace A to remain the presenter's active workspace.
                await AgentSessionActor.run { releaseRetirement.finish(()) }
                let applied = await applyTask.value
                await AgentSessionActor.run {
                    XCTAssertFalse(fixture.host.scope.handoff.providerSwitchBlocksSave(for: session))
                    if refuseSave {
                        XCTAssertFalse(applied)
                        XCTAssertEqual(session.selectedModelRaw, sourceModel)
                        XCTAssertEqual(session.pendingHandoff, sourceHandoff)
                        XCTAssertEqual(session.items.last?.kind, .error)
                        XCTAssertEqual(session.items.last?.text, "Handoff is still preparing this chat's worktree execution location.")
                    } else {
                        XCTAssertTrue(applied, "Post-detach provider switch commit must succeed across presenter A->B switch")
                        XCTAssertEqual(session.selectedModelRaw, "destination-model")
                        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
                        XCTAssertNotNil(session.pendingHandoff.payload)
                        XCTAssertFalse(session.isDirty, "Committed provider switch must persist durably on Host A")
                    }
                    session.isInstallingHandoffWorktreeBindings = false
                    fixture.host.scope.persistence.saver = originalSaver
                }
                XCTAssertNil(vm.providerSwitchPreview, "Workspace B presenter must remain untouched")
                XCTAssertNil(vm.providerSwitchBackgroundOutcome)
                vm.test_providerSwitchRetirement = nil
                vm.test_providerSwitchBeforeSave = nil
            } catch {
                await AgentSessionActor.run {
                    releaseRetirement.finish(())
                    session.isInstallingHandoffWorktreeBindings = false
                    fixture.host.scope.persistence.saver = originalSaver
                }
                vm.test_providerSwitchRetirement = nil
                vm.test_providerSwitchBeforeSave = nil
                throw error
            }
        }

        /// Defect #5 (#1877): On a canonical host, a clear-save failure after physical acceptance
        /// must keep the handover cleared (never restoring `.sending`), keep the session dirty, and
        /// flush the cleared state cleanly during subsequent save / host drain.
        func testCanonicalHostPhysicalAcceptanceClearSaveFailureRetainsClearedStateAndFlushesOnDrain() async throws {
            enum ExpectedClearSaveFailure: Error { case failed }

            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession
            let (sessionID, links, originalSaver) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(session.activeAgentSessionID),
                    XCTUnwrap(fixture.host.scope.linkExecution),
                    fixture.host.scope.persistence.saver
                )
            }

            await vm.openProviderSwitchPreview(agent: .openCode, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            let applied = await vm.applyProviderSwitch(preview.id)
            XCTAssertTrue(applied)

            var ownership: AgentRunOwnership?
            do {
                let staged = await onSessionActor { () -> (AgentRunOwnership, AgentSessionLinkDispatchContext)? in
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)

                    // Stage `.sending` through real canonical send admission + prepareProviderSwitchHandoverForSend.
                    let outcome = await links.providerSwitchSendAdmission(session: session, input: "canonical first send")
                    guard case let .success(maybePreparation) = outcome,
                          let preparation = maybePreparation
                    else {
                        XCTFail("Expected canonical send admission for ready provider switch: \(outcome)")
                        return nil
                    }
                    let prepared = await links.prepareProviderSwitchHandoverForSend(
                        preparation, session: session, stopFence: AgentRunStartStopFence(session: session)
                    )
                    XCTAssertNotNil(prepared)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)

                    let runID = UUID()
                    session.installRunID(runID)
                    let own = session.beginRunAttempt(source: "canonical-clear-save-failure-test")
                    let dispatchID = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: own.attemptID)
                    let context = AgentSessionLinkDispatchContext(dispatchID: dispatchID, isPeriodic: false)
                    XCTAssertTrue(links.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatchID))
                    return (own, context)
                }
                guard let (own, context) = staged else { return }
                ownership = own

                // A thrown saver exercises the uncertain-write boundary of the clear-save.
                var failSaves = true
                var failedSaveAttempts = 0
                await AgentSessionActor.run {
                    fixture.host.scope.persistence.saver = { payload, workspace, count in
                        let shouldFail = await MainActor.run {
                            if failSaves {
                                failedSaveAttempts += 1
                                return true
                            }
                            return false
                        }
                        if shouldFail {
                            throw ExpectedClearSaveFailure.failed
                        }
                        return try await originalSaver(payload, workspace, count)
                    }
                    links.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                }
                try await AsyncTestWait.waitUntil("clear-save attempt settles after physical acceptance") {
                    await AgentSessionActor.run { links.pendingSendEffects.isEmpty }
                }

                XCTAssertGreaterThan(failedSaveAttempts, 0)
                await AgentSessionActor.run {
                    XCTAssertNil(session.pendingHandoff.payload)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                    XCTAssertTrue(session.isDirty, "Failed clear-save must leave dirty state queued for retry/drain")
                }

                // Restore saver and drain Host A to persist the cleared handover.
                failSaves = false
                let drain = await AgentSessionActor.run { fixture.host.beginFinalShutdown() }
                _ = await AgentSessionHostDrainRuntime.shutdown([drain])
                await AgentSessionActor.run {
                    XCTAssertFalse(session.isDirty)
                    _ = session.endRunAttempt(ifCurrent: own, source: "canonical-clear-save-failure-test")
                    fixture.host.scope.persistence.saver = originalSaver
                }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                let persisted = try XCTUnwrap(loaded)
                XCTAssertNil(persisted.pendingHandoffPayload)
                XCTAssertNil(persisted.pendingHandoffProviderSwitchDelivery)
            } catch {
                let activeOwnership = ownership
                await AgentSessionActor.run {
                    if let activeOwnership {
                        _ = session.endRunAttempt(ifCurrent: activeOwnership, source: "canonical-clear-save-failure-test")
                    }
                    fixture.host.scope.persistence.saver = originalSaver
                }
                throw error
            }
        }

        /// Matrix Row 6 (#1877): On a canonical host, provider physical acceptance while a canonical
        /// save is held + concurrent stream mutation (prewrite revision drift) + write-then-throw
        /// must keep acceptance monotonic, never replay, and settle cleared handover + stream delta.
        func testCanonicalHostPhysicalAcceptanceSurvivesPrewriteRevisionDriftAndWriteThenThrow() async throws {
            enum ExpectedWriteThenThrow: Error { case thrownAfterWrite }

            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession
            let (sessionID, links, originalSaver) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(session.activeAgentSessionID),
                    XCTUnwrap(fixture.host.scope.linkExecution),
                    fixture.host.scope.persistence.saver
                )
            }

            await vm.openProviderSwitchPreview(agent: .openCode, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            let applied = await vm.applyProviderSwitch(preview.id)
            XCTAssertTrue(applied)

            let clearSave = TestReleaseFence(name: "canonical clear-save")
            var ownership: AgentRunOwnership?
            do {
                let staged = await onSessionActor { () -> (AgentRunOwnership, AgentSessionLinkDispatchContext)? in
                    let outcome = await links.providerSwitchSendAdmission(session: session, input: "row6 first send")
                    guard case let .success(maybePreparation) = outcome, let preparation = maybePreparation else {
                        XCTFail("Expected canonical send admission: \(outcome)")
                        return nil
                    }
                    let prepared = await links.prepareProviderSwitchHandoverForSend(
                        preparation, session: session, stopFence: AgentRunStartStopFence(session: session)
                    )
                    XCTAssertNotNil(prepared)
                    XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)

                    let runID = UUID()
                    session.installRunID(runID)
                    let own = session.beginRunAttempt(source: "canonical-row6-drift-write-throw")
                    let dispatchID = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: own.attemptID)
                    let context = AgentSessionLinkDispatchContext(dispatchID: dispatchID, isPeriodic: false)
                    XCTAssertTrue(links.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatchID))
                    return (own, context)
                }
                guard let (own, context) = staged else { return }
                ownership = own

                var interceptedFirstClearSave = false
                await AgentSessionActor.run {
                    fixture.host.scope.persistence.saver = { payload, workspace, count in
                        let shouldIntercept = await MainActor.run {
                            if !interceptedFirstClearSave, payload.pendingHandoffProviderSwitchDelivery == nil {
                                interceptedFirstClearSave = true
                                return true
                            }
                            return false
                        }
                        if shouldIntercept {
                            await clearSave.enterAndWait()
                            // Commit the bytes before reporting a failure to the caller.
                            _ = try await originalSaver(payload, workspace, count)
                            throw ExpectedWriteThenThrow.thrownAfterWrite
                        }
                        return try await originalSaver(payload, workspace, count)
                    }
                    links.providerSwitchRecordPhysicalAcceptance(session: session, context: context)
                }
                guard await clearSave.waitUntilEntered() else {
                    clearSave.release()
                    await AgentSessionActor.run {
                        _ = session.endRunAttempt(ifCurrent: own, source: "canonical-row6-drift-write-throw")
                        fixture.host.scope.persistence.saver = originalSaver
                    }
                    return
                }

                // Mutate live stream while the clear-save is held (prewrite revision drift).
                await AgentSessionActor.run {
                    session.appendItem(.assistant("stream delta during held clear-save", sequenceIndex: session.nextSequenceIndex))
                }
                clearSave.release()

                try await AsyncTestWait.waitUntil("held clear-save settles after write-then-throw") {
                    await AgentSessionActor.run { links.pendingSendEffects.isEmpty }
                }

                // Acceptance stays monotonic: handover never reverts to `.sending` and cannot replay.
                let drain = await onSessionActor { () -> AgentSessionHostDrainRuntime? in
                    XCTAssertNil(session.pendingHandoff.payload)
                    XCTAssertNil(session.pendingHandoff.providerSwitchDelivery)
                    XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
                    guard case .success(nil) = await links.providerSwitchSendAdmission(
                        session: session, input: "ordinary follow-up"
                    ) else {
                        XCTFail("Accepted handover must never replay on subsequent sends")
                        return nil
                    }
                    return fixture.host.beginFinalShutdown()
                }
                guard let drain else {
                    await AgentSessionActor.run {
                        _ = session.endRunAttempt(ifCurrent: own, source: "canonical-row6-drift-write-throw")
                        fixture.host.scope.persistence.saver = originalSaver
                    }
                    return
                }

                _ = await AgentSessionHostDrainRuntime.shutdown([drain])
                await AgentSessionActor.run {
                    _ = session.endRunAttempt(ifCurrent: own, source: "canonical-row6-drift-write-throw")
                    fixture.host.scope.persistence.saver = originalSaver
                }
                let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                let persisted = try XCTUnwrap(loaded)
                XCTAssertNil(persisted.pendingHandoffPayload)
                XCTAssertNil(persisted.pendingHandoffProviderSwitchDelivery)
                XCTAssertTrue(
                    persisted.items.contains { $0.text.contains("stream delta during held clear-save") }
                        || (persisted.transcript?.turns.flatMap(\.allActivities).contains { $0.text.contains("stream delta during held clear-save") } == true),
                    "Stream delta accumulated during prewrite revision drift must persist cleanly"
                )
            } catch {
                clearSave.release()
                let activeOwnership = ownership
                await AgentSessionActor.run {
                    if let activeOwnership {
                        _ = session.endRunAttempt(ifCurrent: activeOwnership, source: "canonical-row6-drift-write-throw")
                    }
                    fixture.host.scope.persistence.saver = originalSaver
                }
                throw error
            }
        }

        /// Matrix Row 7 (#1877): Relaunching a canonical host with an uncertain persisted `.sending`
        /// handover and an explicit `notDispatched` input diagnostic must block silent replay, expose
        /// Discard reconciliation, and preserve transcript, provider, worktree bindings, and later draft.
        func testCanonicalHostRelaunchWithUncertainHandoverAndNotDispatchedInputPreservesStateAndBlocksReplay() async throws {
            let fixture = try await makeCanonicalWindowHostFixture()
            let vm = fixture.window.agentModeViewModel
            let session = fixture.sourceSession
            let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }

            await vm.openProviderSwitchPreview(agent: .openCode, model: "destination-model", tabID: session.tabID)
            let preview = try XCTUnwrap(vm.providerSwitchPreview)
            let applied = await vm.applyProviderSwitch(preview.id)
            XCTAssertTrue(applied)

            // Persist uncertain `.sending` handover + explicit `notDispatched` input diagnostic + worktree binding.
            let sampleBinding = AgentSessionWorktreeBinding(
                id: "primary",
                repositoryID: "repo-row7",
                repoKey: "repo-row7",
                logicalRootPath: fixture.directory.path,
                logicalRootName: "repo",
                worktreeID: "wt-row7",
                worktreeRootPath: fixture.directory.path,
                commonGitDir: fixture.directory.path,
                isMainWorktree: true,
                source: "test"
            )
            let saved = await onSessionActor {
                session.worktreeBindings = [sampleBinding]
                session.pendingHandoff.providerSwitchDelivery = .sending
                session.appendItem(.user("unsent user message", sequenceIndex: session.nextSequenceIndex))
                session.appendItem(.system(
                    "Input could not be sent.",
                    sequenceIndex: session.nextSequenceIndex,
                    recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic(
                        reason: "agentInput",
                        outcome: "notDispatched",
                        text: "Stopped before provider dispatch."
                    )
                ))
                session.isDirty = true
                return await fixture.host.scope.persistence.flushSaveRequired(
                    for: session.tabID, workspaceID: fixture.workspace.id
                )
            }
            guard case .success = saved else {
                return XCTFail("Row 7 fixture must persist durably before retiring the host: \(saved)")
            }

            // Retire the old writer and re-open the persisted session through a fresh canonical host.
            try await activateCanonicalHandoffWorkspace(fixture.secondaryWorkspace, in: fixture.window)
            let outcome = await onSessionActor {
                let drain = fixture.host.beginFinalShutdown()
                drain.startIfNeeded()
                return await drain.wait(until: .now.advanced(by: .seconds(5)))
            }
            guard outcome == .released else { return XCTFail("Original canonical host did not release: \(outcome)") }
            await AgentSessionActor.run {
                XCTAssertTrue(fixture.host.scope.hasReleasedWriterClaims)
            }
            try await activateCanonicalHandoffWorkspace(fixture.workspace, in: fixture.window)
            let reopenedHost = vm.runtimeHost
            XCTAssertFalse(reopenedHost === fixture.host)
            let links = try await AgentSessionActor.run { try XCTUnwrap(reopenedHost.scope.linkExecution) }
            if !vm.isAgentModeActive { vm.setAgentModeActive(true) }
            try await AsyncTestWait.waitUntil("select restored canonical tab") { vm.currentTabID == fixture.sourceTabID }
            let reloaded = await vm.ensureSessionReady(
                tabID: fixture.sourceTabID, reconnectActiveProviders: false, expectedWorkspaceID: fixture.workspace.id
            )
            XCTAssertFalse(reloaded === session)
            let blockedOk = await onSessionActor { () -> Bool in
                XCTAssertTrue(reloaded.hasLoadedPersistedState)
                XCTAssertEqual(reloaded.activeAgentSessionID, sessionID)
                XCTAssertEqual(reloaded.pendingHandoff.providerSwitchDelivery, .sending)
                XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(reloaded))
                reopenedHost.w25_refreshSnapshotCache(for: reloaded)
                let cache = reopenedHost.w25_cachedProviderSwitchTab(for: reloaded.tabID)
                XCTAssertEqual(cache?.sessionObjectID, ObjectIdentifier(reloaded))
                XCTAssertEqual(cache?.instructionsForCurrentAgent.isEmpty, false)
                XCTAssertEqual(cache?.provenanceForCurrentAgent.isEmpty, false)

                // 1. Silent replay is blocked.
                guard case .failure(.providerSwitchUnconfirmed) = await links.providerSwitchSendAdmission(
                    session: reloaded, input: "must not silently replay"
                ) else {
                    XCTFail("Uncertain persisted handover must block ordinary sends until reconciled")
                    return false
                }
                // 2. Explicit `notDispatched` diagnostic and worktree binding survived reload.
                XCTAssertTrue(reloaded.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" })
                XCTAssertEqual(reloaded.worktreeBindings, [sampleBinding])
                return true
            }
            guard blockedOk else { return }

            // 3. User types a new draft, then reconciles via explicit Discard handover.
            vm.storeDraftText(for: reloaded.tabID, "preserved post-relaunch draft")
            // Disk hydration can finish before the separate tab activation publishes its composer.
            try await AsyncTestWait.waitUntil("publish restored canonical composer", timeout: 10) {
                let probe = vm.providerSwitchExactOwnerProbe
                let probeMatches = await AgentSessionActor.run { probe?(reloaded) == true }
                return probeMatches && vm.makeComposerSubmitTarget(tabID: reloaded.tabID, session: reloaded) != nil
            }
            XCTAssertNil(vm.providerSwitchDiscardBlocker(reloaded))
            let discard = try XCTUnwrap(vm.requestProviderSwitchBannerAction(for: reloaded, discard: true))
            let discarded = await discard.value
            XCTAssertTrue(discarded, vm.providerSwitchDiscardBlocker(reloaded) ?? "Discard did not settle its required save")

            await AgentSessionActor.run {
                XCTAssertNil(reloaded.pendingHandoff.payload)
                XCTAssertNil(reloaded.pendingHandoff.providerSwitchDelivery)
                XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(reloaded))
                XCTAssertEqual(reloaded.selectedAgent, .openCode)
                XCTAssertEqual(reloaded.worktreeBindings, [sampleBinding])
                XCTAssertTrue(reloaded.items.contains { $0.kind == .user && $0.text == "unsent user message" })
                XCTAssertTrue(reloaded.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" })
                XCTAssertEqual(vm.test_drafts.text(for: reloaded.tabID), "preserved post-relaunch draft")
            }
            let storedAfterDiscard = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
            let persisted = try XCTUnwrap(storedAfterDiscard)
            XCTAssertNil(persisted.pendingHandoffPayload)
            XCTAssertNil(persisted.pendingHandoffProviderSwitchDelivery)
        }

        func testProviderSwitchScaleThreeHundredSavedChatsThreeWindowsTenLinks() async throws {
            let clock = ContinuousClock()
            let fixtureStarted = clock.now
            let reads = ProviderSwitchScaleReads()
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in await reads.record(id) }
            var fixtures: [Fixture] = []
            do {
                // Keep repository indexing independent of the 300 real saved-session writes.
                for _ in 0 ..< 3 {
                    try await fixtures.append(makeFixture(isolatedRepository: true))
                }
                for fixture in fixtures {
                    await fixture.window.workspaceManager.awaitWorkspaceReloadForTesting()
                }
                // Each real window fixture owns an explicit private catalog. Reinstall those
                // captured catalogs after construction notifications settle; this is not coverage
                // of the still-open #1422 new-window canonical-selection change.
                for fixture in fixtures {
                    fixture.window.workspaceManager.workspaces = [fixture.workspace]
                    fixture.window.workspaceManager.activeWorkspace = fixture.workspace
                }
                let first = fixtures[0]
                let sourceID = try await AgentSessionActor.run { try XCTUnwrap(first.sourceSession.activeAgentSessionID) }
                let manager = first.window.workspaceManager
                let workspaceID = try XCTUnwrap(manager.activeWorkspaceID)
                var preparedIDs: [UUID] = []
                var preparedTabs: [UUID] = []
                var savedTabs: [ComposeTabState] = []
                for index in 0 ..< 297 {
                    let id = UUID()
                    let tab = UUID()
                    let saved = AgentSession(
                        id: id,
                        workspaceID: workspaceID,
                        composeTabID: tab,
                        name: "Saved \(index)",
                        items: [
                            AgentChatItemPersist(from: .user("saved request \(index)", sequenceIndex: 0)),
                            AgentChatItemPersist(from: .assistant("retained reply \(index)", sequenceIndex: 1))
                        ],
                        parentSessionID: index < 7 ? sourceID : nil,
                        createdByOverseerSessionID: index < 7 ? sourceID : nil,
                        isMCPOriginated: index < 7
                    )
                    let workspace = try XCTUnwrap(manager.workspace(withID: workspaceID))
                    _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
                    savedTabs.append(.init(id: tab, name: "Saved \(index)", activeAgentSessionID: id))
                    if index < 7 {
                        preparedIDs.append(id)
                        preparedTabs.append(tab)
                    }
                }
                // Time the workload against 300 already-saved chats, not their manufacture.
                // The 10-second ceiling now covers less work: catalog publication, seven prepares,
                // bridge/grant setup, and provider-switch/restore work. It is a coarse regression
                // ceiling, not a claim of unchanged end-to-end latency or faster persistence.
                // Report excluded fixture cost and measured phases separately for load diagnosis.
                let started = clock.now
                let fixtureElapsed = fixtureStarted.duration(to: started)
                // Publish the completed fixture once; intermediate catalog growth is not under test.
                let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspaceID })
                manager.workspaces[workspaceIndex].composeTabs.append(contentsOf: savedTabs)
                await first.viewModel.test_syncWorkspaceInputsToRuntime()
                for (id, tab) in zip(preparedIDs, preparedTabs) {
                    // These seven nodes belong to the already composed legacy window; load
                    // its ordinary bound tabs without invoking saved-target preparation.
                    let session = await first.viewModel.session(for: tab)
                    let hasSessionID = await AgentSessionActor.run { session.activeAgentSessionID != nil }
                    if !hasSessionID {
                        let installed = await first.viewModel.test_installPersistentSessionBinding(sessionID: id, on: session)
                        _ = try XCTUnwrap(installed)
                    }
                    let loaded = await first.viewModel.ensureSessionReady(tabID: tab, reconnectActiveProviders: false)
                    XCTAssertTrue(loaded === session)
                    await AgentSessionActor.run {
                        XCTAssertEqual(loaded.activeAgentSessionID, id)
                        XCTAssertTrue(loaded.permitsBoundOperationAndSave)
                    }
                }
                let preparedAt = clock.now
                // An agreeing recovered catalog replica does not become a second payload writer.
                try fixtures[2].window.workspaceManager.workspaces.append(XCTUnwrap(manager.workspace(withID: workspaceID)))
                let windows = fixtures.map(\.window)
                await AgentSessionActor.run {
                    let replica = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [sourceID], includeRuntimeOwners: true)
                    XCTAssertFalse(replica.ambiguousSessionIDs.contains(sourceID))
                    XCTAssertTrue(replica.uniqueRuntimeOwners[sourceID]?.session === first.sourceSession)
                }
                WindowStatesManager.shared.syncAgentSessionLinksHostTopologySnapshot()
                let host = WindowStatesManager.shared.agentSessionLinksHost
                let authority = DomainAgentSessionLinkAuthority(identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()))
                let bridge = await AgentSessionActor.run {
                    let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: host, toolAdvertisementInvalidator: { _ in })
                    bridge.attach(host: host)
                    return bridge
                }
                do {
                    let nodes = fixtures.map { ($0.viewModel, $0.sourceSession) }
                        + preparedTabs.compactMap { tab in first.viewModel.sessions[tab].map { (first.viewModel, $0) } }
                    XCTAssertEqual(nodes.count, 10)
                    let activeWorkspaceIDs = fixtures.map(\.window.workspaceManager.activeWorkspaceID)
                    let nodeSessionIDs = try await onSessionActor { () -> [UUID] in
                        for (index, node) in nodes.prefix(2).enumerated() {
                            let endpoint = try XCTUnwrap(
                                node.0.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: node.1.tabID),
                                "Node \(index) lost its endpoint: runtime matches=\(node.0.test_sessions[node.1.tabID] === node.1), session=\(String(describing: node.1.activeAgentSessionID)), active workspace=\(String(describing: activeWorkspaceIDs[index]))"
                            )
                            let activation = await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() })
                            XCTAssertNotNil(activation)
                        }
                        var ids: [UUID] = []
                        for node in nodes {
                            try ids.append(XCTUnwrap(node.1.activeAgentSessionID))
                        }
                        for targetID in ids.dropFirst() {
                            let result = await bridge.addMonitorLink(
                                observerSessionID: sourceID,
                                rawTargetSessionID: targetID.uuidString
                            )
                            guard case .added = result else {
                                XCTFail("Expected direct grant, got \(result)")
                                throw CancellationError()
                            }
                        }
                        let reverse = await bridge.addMonitorLink(observerSessionID: ids[1], rawTargetSessionID: sourceID.uuidString)
                        guard case .added = reverse else {
                            XCTFail("Expected independent reverse grant")
                            throw CancellationError()
                        }
                        return ids
                    }
                    let linkedAt = clock.now
                    let grants = await authority.links(forObserver: sourceID)
                    let reverseGrants = await authority.links(forObserver: nodeSessionIDs[1])
                    XCTAssertEqual(grants.items.count + reverseGrants.items.count, 10)
                    let (endpoints, parents, worktrees, activations) = await AgentSessionActor.run {
                        (
                            nodes.map { $0.0.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: $0.1.tabID) },
                            nodes.map(\.1.parentSessionID),
                            nodes.map(\.1.worktreeBindings),
                            nodes.prefix(2).map(\.1.oversight.overseerActivation)
                        )
                    }
                    var providerCalls = 0
                    for fixture in fixtures {
                        fixture.viewModel.test_providerSwitchStart = { _, _, _ in await MainActor.run { providerCalls += 1 } }
                    }
                    let target = nodes[3]
                    for node in [nodes[0], target] {
                        await node.0.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: node.1.tabID)
                        let id = try XCTUnwrap(node.0.providerSwitchPreview?.id)
                        let applied = await node.0.applyProviderSwitch(id)
                        XCTAssertTrue(applied)
                    }
                    // Simulate the durable possible-write fault, then restore through the ordinary exact
                    // saved-session loader, not a preview/seed ledger or a provider probe.
                    let persisted = await onSessionActor {
                        target.1.pendingHandoff.providerSwitchDelivery = .sending
                        target.1.appendItem(.user("uncertain input", sequenceIndex: target.1.nextSequenceIndex))
                        target.1.isDirty = true
                        return await target.0.test_persistence.flushSaveRequired(for: target.1.tabID, workspaceID: workspaceID)
                    }
                    guard case .success = persisted else {
                        XCTFail("Uncertainty fixture must be durable")
                        throw CancellationError()
                    }
                    await AgentSessionActor.run { target.1.hasLoadedPersistedState = false }
                    let restored = await target.0.ensureSessionReady(tabID: target.1.tabID, reconnectActiveProviders: false)
                    XCTAssertTrue(restored === target.1)
                    try await onSessionActor {
                        guard case .failure(.providerSwitchUnconfirmed) = await target.0.test_linkExecution.providerSwitchSendAdmission(session: restored, input: "not replayed") else {
                            XCTFail("Restore must block every new input")
                            throw CancellationError()
                        }
                    }
                    await target.0.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: restored.tabID)
                    let orphan = await AgentSessionActor.run { restored.pendingHandoff }
                    target.0.cancelProviderSwitchPreview()
                    await AgentSessionActor.run { XCTAssertEqual(restored.pendingHandoff, orphan) }
                    await target.0.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: restored.tabID)
                    target.0.providerSwitchPreview?.selected = .history
                    let reviewID = try XCTUnwrap(target.0.providerSwitchPreview?.id)
                    let reviewed = await target.0.applyProviderSwitch(reviewID)
                    XCTAssertTrue(reviewed)
                    try await onSessionActor {
                        XCTAssertTrue(restored.pendingHandoff.payload?.contains("uncertain input") == true)
                        guard case .success(.some) = await target.0.test_linkExecution.providerSwitchSendAdmission(session: restored, input: "new ordinary input", renewed: true) else {
                            XCTFail("Reviewed carrier should admit new input")
                            throw CancellationError()
                        }
                    }
                    await first.viewModel.openProviderSwitchPreview(agent: .openCode, model: "unknown-window", tabID: first.sourceTabID)
                    let discardID = try XCTUnwrap(first.viewModel.providerSwitchPreview?.id)
                    let discarded = await first.viewModel.applyProviderSwitch(discardID, discard: true)
                    XCTAssertTrue(discarded)
                    let expectedReadIDs = await AgentSessionActor.run { () -> Set<UUID> in
                        XCTAssertEqual(nodes.map { $0.0.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: $0.1.tabID) }, endpoints)
                        XCTAssertEqual(nodes.map(\.1.parentSessionID), parents)
                        XCTAssertEqual(nodes.map(\.1.worktreeBindings), worktrees)
                        XCTAssertEqual(nodes.prefix(2).map(\.1.oversight.overseerActivation), activations)
                        XCTAssertTrue(nodes.allSatisfy { $0.1.agentTask == nil && $0.1.codexController == nil && $0.1.claudeController == nil && $0.1.acpController == nil })
                        XCTAssertEqual(first.viewModel.test_sessions.values.count(where: { $0.hasLoadedPersistedState && $0.activeAgentSessionID != nil }), 8)
                        return Set(nodes.compactMap(\.1.activeAgentSessionID))
                    }
                    let after = await authority.links(forObserver: sourceID)
                    let afterReverse = await authority.links(forObserver: nodeSessionIDs[1])
                    XCTAssertEqual(after.items.map(\.linkID), grants.items.map(\.linkID))
                    XCTAssertEqual(after.items.map(\.generation), grants.items.map(\.generation))
                    XCTAssertEqual(afterReverse.items.map(\.linkID), reverseGrants.items.map(\.linkID))
                    let pointReads = await reads.snapshot()
                    XCTAssertTrue(Set(pointReads).isSubset(of: expectedReadIDs), "No unrelated saved transcript may hydrate")
                    XCTAssertEqual(Set(pointReads), expectedReadIDs)
                    XCTAssertEqual(providerCalls, 0)
                    let finished = clock.now
                    let elapsed = started.duration(to: finished)
                    let phases = "fixtureSetup=\(fixtureElapsed) prepare=\(started.duration(to: preparedAt)) links=\(preparedAt.duration(to: linkedAt)) switchesAndChecks=\(linkedAt.duration(to: finished))"
                    print("PROVIDER_SWITCH_SCALE saved=300 windows=3 links=10 prepared=7 pointReads=\(pointReads.count) providerCalls=\(providerCalls) \(phases) elapsed=\(elapsed)")
                    XCTAssertLessThan(elapsed, .seconds(10), phases)
                    await AgentSessionActor.run {
                        bridge.freezeForTermination()
                        AgentSessionLinkRuntimeBridge.shared.attach(host: host)
                    }
                } catch {
                    await AgentSessionActor.run {
                        bridge.freezeForTermination()
                        AgentSessionLinkRuntimeBridge.shared.attach(host: host)
                    }
                    throw error
                }
            } catch {
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                for fixture in fixtures.reversed() {
                    await cleanup(fixture)
                }
                throw error
            }
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
            for fixture in fixtures.reversed() {
                await cleanup(fixture)
            }
        }

        private func summaryMonitorContext(_ fixture: Fixture) async throws -> (DomainAgentSessionLinkEndpointIdentity, AgentSessionLinkPassiveStatusNotices.Sample) {
            try await AgentSessionActor.run {
                let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.sourceTabID))
                let target = DomainAgentSessionLinkEndpointIdentity(windowID: 99, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1)
                let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: endpoint.sessionID, linkSetRevision: 1,
                    items: [.init(targetSessionID: target.sessionID, displayName: "Summary lane", capabilityNames: ["poll", "read"], reference: reference)]
                ), to: endpoint)
                return (endpoint, .init(reference: reference, targetEndpoint: target, targetSessionID: target.sessionID, displayName: "Summary lane", status: .running))
            }
        }

        private func publishSwitchWake(
            _ fixture: Fixture, endpoint: DomainAgentSessionLinkEndpointIdentity,
            onScheduled: @AgentSessionActor () -> Void = {}
        ) async throws -> AgentSessionLinkAutoWakeAttempt {
            let session = fixture.sourceSession
            return try await AgentSessionActor.run {
                let runID = try XCTUnwrap(session.runID)
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(.init(
                    runID: runID, routeToken: .init(runID: runID, observerEndpoint: endpoint, connectionID: UUID(), routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1),
                    projectionRevision: 1, hasAgentSessionLink: true, hasAnyActiveLink: true
                ), to: endpoint)
                let target = DomainAgentSessionLinkEndpointIdentity(windowID: 99, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1)
                let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: endpoint.sessionID, linkSetRevision: 1,
                    items: [.init(targetSessionID: target.sessionID, displayName: "Lane", capabilityNames: ["poll", "read", "send_when_idle", "wait"], reference: reference)]
                ), to: endpoint)
                session.oversight.autoWakeOnUpdates = true
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(.init(
                    observerEndpoint: endpoint, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: 1,
                    isEnabled: true, isDeliverable: true,
                    entries: [.init(reference: reference, targetEndpoint: target, targetSessionID: target.sessionID, displayName: "Lane", fromStatus: .running, toStatus: .idle, observedAt: Date(), idleForSend: true, latestVisibleAssistantPreview: "Done.", changeSequence: 1, edgeSequence: 1)],
                    unacknowledgedOverflowCount: 0, overflowProduced: 0,
                    autoWakeLanes: [.init(reference: reference, targetEndpoint: target, targetSessionID: target.sessionID, isEffectivelySelected: true)]
                ), to: endpoint)
                // A refused wake can settle as soon as this actor yields.
                let attempt = try XCTUnwrap(session.oversight.pendingAutoWake)
                onScheduled()
                return attempt
            }
        }

        private func composerClaim(_ fixture: Fixture, text: String) async throws -> AgentModeViewModel.AgentComposerSubmitClaim {
            let target = try XCTUnwrap(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.sourceTabID, session: fixture.sourceSession))
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: text)
            guard case let .claimed(claim) = await fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { throw CancellationError() }
            return claim
        }

        private func switchCarrier(padding: Int = 0) throws -> String {
            let request = AgentChatItem.user(String(repeating: "h", count: max(0, padding)), sequenceIndex: 0)
            let turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
            return try switchCarrier(of: AgentTranscript(turns: [turn]))
        }

        private func switchCarrier(of transcript: AgentTranscript) throws -> String {
            let source = try AgentProviderHandover.Source(provider: "source", model: "source-model")
            return try AgentProviderHandover.render(AgentProviderHandover.history(
                AgentProviderHandover.project(transcript), source: source, historyReference: nil
            ))
        }

        private func installSwitch(_ fixture: Fixture, padding: Int = 0) async throws {
            // Fixture-local availability only: never call a connect/login/provider API or write defaults.
            fixture.window.promptManager.apiSettingsViewModel?.isOpenCodeConnected = true
            XCTAssertTrue(fixture.viewModel.agentAvailabilityContext.openCodeAvailable)
            // A switch saves this chat's own history, which is also what a send carries.
            let transcript = await AgentSessionActor.run { fixture.sourceSession.transcript }
            let payload = try padding == 0 ? switchCarrier(of: transcript) : switchCarrier(padding: padding)
            await AgentSessionActor.run {
                fixture.sourceSession.pendingHandoff = .init(payload: payload, createdAt: Date(), sourceItemID: fixture.sourceSession.items.last?.id, providerSwitchDelivery: .ready)
                fixture.viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: fixture.sourceSession)
            }
        }

        private func switchPreparation(_ fixture: Fixture, input: String = "ordinary input") async throws -> AgentProviderSwitchSendPreparation {
            let outcome = await onSessionActor {
                await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: fixture.sourceSession, input: input)
            }
            guard case let .success(preparation) = outcome else { throw CancellationError() }
            return try XCTUnwrap(preparation)
        }
    #endif

    private func withFixture(computerUseReady: Bool = false, sourceAutoEditEnabled: Bool = false, isolatedRepository: Bool = false, rejectRunner: (@MainActor @Sendable (AgentProviderKind) -> Void)? = nil, refusesStartSlot: Bool = false, failsBootstrap: Bool = false, _ body: (Fixture) async throws -> Void) async throws {
        GlobalSettingsStore.shared.setFeatures([.history: true])
        defer { GlobalSettingsStore.shared.setFeatures([.history: false]) }
        let fixture = try await makeFixture(computerUseReady: computerUseReady, sourceAutoEditEnabled: sourceAutoEditEnabled, isolatedRepository: isolatedRepository, rejectRunner: rejectRunner, refusesStartSlot: refusesStartSlot, failsBootstrap: failsBootstrap)
        do {
            try await body(fixture)
        } catch {
            await cleanup(fixture)
            throw error
        }
        await cleanup(fixture)
    }

    private func makeFixture(computerUseReady: Bool = false, pickerProviderConstruction: (() -> Void)? = nil, sourceAutoEditEnabled: Bool = false, isolatedRepository: Bool = false, rejectRunner: (@MainActor @Sendable (AgentProviderKind) -> Void)? = nil, refusesStartSlot: Bool = false, failsBootstrap: Bool = false) async throws -> Fixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionLinkHandoffInheritanceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let repositoryURL = isolatedRepository ? rootURL.appendingPathComponent("repository", isDirectory: true) : rootURL
        if isolatedRepository {
            try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
        }

        let previousAutoStart = pickerProviderConstruction == nil ? GlobalSettingsStore.shared.mcpAutoStart() : nil
        if previousAutoStart != nil { GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false) }
        let window: WindowState
        #if DEBUG
            if computerUseReady || pickerProviderConstruction != nil || rejectRunner != nil {
                window = WindowState(agentModeViewModelFactory: { windowID, prompt, manager, server in
                    let claudeFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = if let pickerProviderConstruction {
                        { _, _, _, _ in
                            pickerProviderConstruction()
                            preconditionFailure("Picker must never construct a native provider")
                        }
                    } else {
                        nil
                    }
                    let vm = AgentModeViewModel(
                        testWindowID: windowID,
                        codexControllerFactory: { _, _, _, _, _, _ in
                            pickerProviderConstruction?()
                            preconditionFailure("Fixture must stop before provider transport")
                        },
                        claudeControllerFactory: claudeFactory,
                        acpProviderFactory: { agent, model in
                            if refusesStartSlot {
                                return UnstartedACPProvider()
                            }
                            if let rejectRunner {
                                await rejectRunner(agent)
                                if failsBootstrap { return UnstartedACPProvider() }
                                throw CocoaError(.fileReadUnknown)
                            }
                            return try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: model)
                        },
                        mcpServerEnabler: {
                            guard let rejectRunner, !failsBootstrap else { return true }
                            await rejectRunner(.codexExec)
                            return false
                        },
                        testMCPServer: server,
                        testWorkspaceFileContextStore: prompt.workspaceFileContextStore,
                        testCodexComputerUseCompanionReady: { true }, testCodexComputerUseReservedEntryExists: { false }
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    vm.test_setupObservers()
                    return vm
                }, contextBuilderProviderFactory: { _, _, _, _ in preconditionFailure("Parity fixture never runs Context Builder") })
            } else { window = WindowState() }
        #else
            window = WindowState()
        #endif
        WindowStatesManager.shared.registerWindowState(window)
        if let previousAutoStart { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        await window.workspaceManager.awaitInitialized()

        let defaultsDomain = "ProviderSwitchTests.\(UUID())"
        do {
            let workspace = window.workspaceManager.createWorkspace(
                name: "Handoff inheritance \(UUID().uuidString.prefix(8))",
                repoPaths: [repositoryURL.path],
                ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "agentSessionLinkHandoffInheritanceTests"
            )

            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let sourceTabID = UUID()
            let sourceSessionID = UUID()
            let sourceTab = ComposeTabState(
                id: sourceTabID,
                name: "Source",
                activeAgentSessionID: sourceSessionID
            )
            let workspaceIndex = try XCTUnwrap(
                window.workspaceManager.workspaces.firstIndex(where: { $0.id == activeWorkspace.id })
            )
            window.workspaceManager.workspaces[workspaceIndex].customStoragePath = rootURL.appendingPathComponent("sessions", isDirectory: true)
            let persistedSource = AgentSession(
                id: sourceSessionID,
                workspaceID: activeWorkspace.id,
                composeTabID: sourceTabID,
                name: "Source",
                items: [
                    AgentChatItemPersist(from: .user("Source user", sequenceIndex: 0)),
                    AgentChatItemPersist(from: .assistant("Source assistant", sequenceIndex: 1))
                ],
                autoEditEnabled: sourceAutoEditEnabled
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                persistedSource, for: window.workspaceManager.workspaces[workspaceIndex]
            )
            window.workspaceManager.workspaces[workspaceIndex].composeTabs = [sourceTab]
            window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = sourceTabID
            window.promptManager.loadComposeTabsFromWorkspace(
                window.workspaceManager.workspaces[workspaceIndex],
                syncPromptText: true
            )

            let viewModel = window.agentModeViewModel
            let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsDomain))
            let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: rootURL.appendingPathComponent("settings.json")))
            viewModel.modelRouterSettingsStore = settings
            await viewModel.test_ensureRuntimeBootstrapped()
            let sourceSession = await viewModel.ensureSessionReady(tabID: sourceTabID)
            XCTAssertEqual(
                window.workspaceManager.activeAgentSessionID(forTabID: sourceTabID),
                sourceSessionID
            )
            try await AgentSessionActor.run {
                XCTAssertEqual(sourceSession.activeAgentSessionID, sourceSessionID)
                let sourceToken = try XCTUnwrap(
                    sourceSession.permitsBoundOperationAndSave ? sourceSession.currentRestorationBindingToken : nil,
                    "Handoff requires a restored source payload."
                )
                XCTAssertEqual(sourceSession.qualifiedRestorationReadiness, .authoritative(sourceToken, .persistedPayloadApplied))
                XCTAssertEqual(sourceSession.items.count, 2)
            }
            viewModel.setAgentModeActive(true)
            #if DEBUG
                try await waitForOwnerValidatedSessionList(viewModel)
            #endif

            return Fixture(
                window: window,
                rootURL: rootURL,
                defaultsDomain: defaultsDomain,
                viewModel: viewModel,
                sourceTabID: sourceTabID,
                sourceSession: sourceSession,
                workspace: window.workspaceManager.workspaces[workspaceIndex]
            )
        } catch {
            UserDefaults.standard.removePersistentDomain(forName: defaultsDomain)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: rootURL)
            throw error
        }
    }

    private func cleanup(_ fixture: Fixture) async {
        UserDefaults.standard.removePersistentDomain(forName: fixture.defaultsDomain)
        fixture.window.beginClose()
        await fixture.window.tearDown()
        WindowStatesManager.shared.unregisterWindowState(fixture.window)
        try? FileManager.default.removeItem(at: fixture.rootURL)
    }

    private actor ProviderSwitchScaleReads {
        private var ids: [UUID] = []
        func record(_ id: UUID) {
            ids.append(id)
        }

        func snapshot() -> [UUID] {
            ids
        }
    }

    private struct Fixture {
        let window: WindowState
        let rootURL: URL
        let defaultsDomain: String
        let viewModel: AgentModeViewModel
        let sourceTabID: UUID
        let sourceSession: AgentModeViewModel.TabSession
        let workspace: WorkspaceModel
    }
}

/// Lets a run get as far as its start slot, or its launch. It never answers.
private struct UnstartedACPProvider: ACPAgentProvider {
    let providerID = ACPProviderID.openCode

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        ACPLaunchConfiguration(
            providerID: providerID, command: "/usr/bin/false", arguments: [], environment: [:],
            workingDirectory: request.workspacePath, additionalPathHints: [], enableDebugLogging: false
        )
    }

    func makeSessionConfiguration(for request: ACPRunRequest, mcpServer _: RepoPromptMCPServerConfiguration) throws -> ACPSessionConfiguration {
        ACPSessionConfiguration(
            mode: .new, workingDirectory: request.workspacePath ?? FileManager.default.temporaryDirectory.path, mcpServers: []
        )
    }

    func buildPromptBlocks(for _: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        XCTFail("A failed start must not build a prompt")
        return []
    }

    func normalizeSessionUpdate(_: [String: Any], sessionID _: String) -> [NormalizedAgentRuntimeEvent] {
        []
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }
}

/// Minimal runtime for the B2 late-transfer-write regression: tears down immediately and
/// reports a fixed session ref, so the transfer completion path is exercised without a provider.
private actor LateTransferFakeRuntime: NativeAgentRuntimeControlling {
    let sessionRefID: String
    var hasActiveSession = false
    var hasTurnInFlight = false
    var holdTeardown = false

    init(sessionRefID: String = "late-claude-ref") {
        self.sessionRefID = sessionRefID
    }

    private var teardownStarted = false
    private var teardownStartedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    var events: AsyncStream<NativeAgentRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    func availableSlashCommands() async -> [NativeAgentRuntimeSlashCommand] {
        []
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}
    func currentSessionRef() async -> NativeAgentRuntimeSessionRef {
        teardownStarted = true
        teardownStartedContinuation?.resume()
        if holdTeardown {
            await withCheckedContinuation { releaseContinuation = $0 }
        }
        return .init(sessionID: sessionRefID)
    }

    func setHoldTeardown(_ value: Bool) {
        holdTeardown = value
    }

    func waitUntilTeardownStarted() async {
        if teardownStarted { return }
        await withCheckedContinuation { teardownStartedContinuation = $0 }
    }

    func releaseTeardown() {
        holdTeardown = false
        releaseContinuation?.resume()
    }

    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) {}
    func shutdown() {}
    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) {}
    func startOrResume(existingSessionID: String?, model: String?, effortLevel: NativeAgentRuntimeEffortLevel?, systemPromptOverride: String?) -> NativeAgentRuntimeSessionRef {
        .init(sessionID: sessionRefID)
    }

    func sendUserMessage(_ text: String) -> UUID {
        UUID()
    }

    func interruptTurn(reason: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }
}
