import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class AgentSessionLinkLateQualificationTests: XCTestCase {
        func testClaudeRunnerUsesOnlyCatalogReturnedBeforePhysicalInput() async throws {
            try await exerciseRunner(.claudeCode)
        }

        func testCodexReconnectUsesOnlyCatalogReturnedBeforePhysicalInput() async throws {
            try await exerciseRunner(.codexExec)
        }

        func testClaudeRunnerRetainsActualOfferAcrossBenignPolicyRenewalAndUnrelatedRevisionChurn() async throws {
            try await exerciseRetainedOffer(.benign)
        }

        func testAbsentOfferCannotResurrectUntilFreshPositiveList() async throws {
            try await exerciseRetainedOffer(.absentThenFresh)
        }

        func testRegistrationReplacementCannotInheritPredecessorOffer() async throws {
            try await exerciseRetainedOffer(.registrationReplacement)
        }

        func testReconnectionCannotInheritPredecessorOffer() async throws {
            try await exerciseRetainedOffer(.reconnect)
        }

        func testAmbiguousReturnedDefinitionCannotRetainOffer() async throws {
            try await exerciseRetainedOffer(.ambiguous)
        }

        func testCatalogCaptureCannotBorrowAnotherBindingIncarnation() async throws {
            try await exerciseRetainedOffer(.mismatchedIngress)
        }

        func testAvailabilityProducerABAVetoesRetainedOffer() async throws {
            try await exerciseRetainedOffer(.availabilityABA)
        }

        func testActualOfferCapturesConsentExpiryWithoutTimer() async throws {
            try await exerciseRetainedOffer(.expiry)
        }

        func testCommittedDeletionInvalidatesActualOfferBeforeCleanup() async throws {
            try await exerciseRetainedOffer(.committedDeletion)
        }

        func testReversibleDeletionInvalidatesActualOffersOnBeginAndFailure() async throws {
            try await exerciseRetainedOffer(.failedDeletion)
        }

        func testBenignTransferRoutelessListInvalidatesCompleteListUntilFreshPositiveList() async throws {
            try await exerciseRetainedOffer(.benignTransferList)
        }

        private enum RetainedOfferCase {
            case benign, benignTransferList, absentThenFresh, reconnect, ambiguous, mismatchedIngress, availabilityABA, expiry, committedDeletion, failedDeletion, registrationReplacement

            var qualifies: Bool {
                self == .benign || self == .absentThenFresh || self == .expiry
            }
        }

        private func exerciseRetainedOffer(_ scenario: RetainedOfferCase) async throws {
            try await MCPSharedServerTestLease.shared.withIsolatedBootstrapSocket { _ in
                try await self.exerciseRunner(.claudeCode, catalogBeforeSend: scenario.qualifies, retainedOffer: scenario)
            }
        }

        private func exerciseRunner(_ kind: AgentProviderKind) async throws {
            // These are the two sides of the physical-input boundary, not provider permutations.
            for beforeSend in [true, false] {
                try await MCPSharedServerTestLease.shared.withIsolatedBootstrapSocket { _ in
                    try await self.exerciseRunner(kind, catalogBeforeSend: beforeSend)
                }
            }
        }

        private func exerciseRunner(_ kind: AgentProviderKind, catalogBeforeSend: Bool, retainedOffer: RetainedOfferCase? = nil) async throws {
            let reusesConnection = retainedOffer != nil
            let manager = ServerNetworkManager.shared
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
            let windowID = window.windowID
            WindowStatesManager.shared.registerWindowState(window)
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
            let vm = window.agentModeViewModel
            let wasClaudeConnected = window.apiSettingsViewModel.isClaudeCodeConnected
            let wasCodexConnected = window.apiSettingsViewModel.isCodexConnected
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let wasDecisionSuppressed = bridge.delegationScopes.test_suppressDecisionDelivery
            let provider = HeldDiscoveryProvider()
            let clientName = kind == .codexExec ? AgentProviderKind.codexMCPClientID : AgentProviderKind.claudeMCPClientID
            let runID = UUID()
            var runRouteID = windowID
            var fixtureWorkspace: WorkspaceModel?
            let authority = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: windowID)
            let observerTab = UUID()
            let targetTab = UUID()
            var transports: [PersistentMCPTestEndpoint] = []
            var initialPolicy: MCPRunRoutingCleanupReceipt?
            var grant: DomainAgentSessionLinkReference?
            var session: AgentTabSession?
            var native: ClaudeNativeProcessSessionController?
            var expiringScope: DomainDelegationScopeRecord?
            let codex = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder(), processID: getpid())
            let frames = WrittenFrames()
            let cleanup: @MainActor () async -> Void = {
                session?.oversight.autoWakeOnUpdates = false
                session?.agentTask?.cancel()
                session?.codexEventTask?.cancel()
                if let native { await native.shutdown() }
                await codex.shutdown()
                await session?.agentTask?.value
                await provider.shutdown()
                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                await manager.debugSetCatalogOfferRouteForTesting(nil)
                if let expiringScope {
                    bridge.delegationScopes.revoke(scopeID: expiringScope.id)
                }
                bridge.delegationScopes.test_suppressDecisionDelivery = wasDecisionSuppressed
                if let grant {
                    await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation)
                }
                for transport in transports {
                    transport.client.close()
                    await transport.connectionManager.stop()
                    await manager.debugRemoveConnection(transport.connectionID)
                }
                if let initialPolicy { await manager.cleanupRunRoutingState(ownedBy: initialPolicy) }
                await manager.clearClientConnectionPolicy(for: clientName, windowID: runRouteID, runID: runID)
                await manager.cleanupRunRoutingState(for: runID, windowID: runRouteID)
                window.apiSettingsViewModel.isClaudeCodeConnected = wasClaudeConnected
                window.apiSettingsViewModel.isCodexConnected = wasCodexConnected
                await vm.test_retireAndCancelFixture()
                await window.tearDown()
                if let fixtureWorkspace {
                    let deleted = await authority.delete(workspaceID: fixtureWorkspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied)
                    let directory = window.workspaceManager.workspaceFileURL(for: fixtureWorkspace).deletingLastPathComponent()
                    if FileManager.default.fileExists(atPath: directory.path) {
                        do { try FileManager.default.removeItem(at: directory) }
                        catch { XCTFail("Remove late-qualification fixture storage: \(error)") }
                    }
                }
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            do {
                await window.workspaceManager.awaitInitialized()
                var workspace = WorkspaceModel(name: "Late catalog qualification", repoPaths: [])
                workspace.composeTabs = [
                    ComposeTabState(id: observerTab, name: "Observer", activeAgentSessionID: UUID()),
                    ComposeTabState(id: targetTab, name: "Target", activeAgentSessionID: UUID())
                ]
                workspace.activeComposeTabID = observerTab
                let created = try await authority.create(workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace))
                guard created.disposition == .applied else { throw MCPError.internalError("Late-qualification fixture workspace was not committed") }
                fixtureWorkspace = workspace
                for tab in workspace.composeTabs {
                    let payload = try AgentSession(id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id, composeTabID: tab.id, name: tab.name, agentKind: kind.rawValue, autoWakeOnOversightUpdates: false)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                }
                let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                let observer = await vm.ensureSessionReady(tabID: observerTab, reconnectActiveProviders: false)
                session = observer
                let target = await vm.ensureSessionReady(tabID: targetTab, reconnectActiveProviders: false)
                observer.installRunID(runID)
                observer.appendItem(.user("ordinary baseline", sequenceIndex: observer.nextSequenceIndex))
                observer.appendItem(.assistant("ordinary conclusion", sequenceIndex: observer.nextSequenceIndex))
                observer.runState = .completed
                vm.refreshDerivedTranscriptState(for: observer, publishActivePresentation: false)
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: observerTab)
                let exactRouteID = endpoint.windowID
                runRouteID = exactRouteID
                XCTAssertNotEqual(exactRouteID, windowID, "Provider policy belongs to the admitted writer's route")
                let targetID = try XCTUnwrap(target.activeAgentSessionID)
                if retainedOffer == .expiry {
                    let grantee = endpoint.sessionID
                    bridge.delegationScopes.test_suppressDecisionDelivery = true
                    let request = try bridge.delegationScopes.requestScope(
                        requesterSessionID: grantee, requesterTabID: nil, kind: .session(targetSessionID: targetID),
                        capabilities: [.observe, .control, .restructure], guardrails: .init(), expiresInSeconds: 60,
                        reason: nil, idempotencyKey: nil
                    ).get()
                    expiringScope = try bridge.delegationScopes.approve(requestID: request.id).get()
                }
                let added = await bridge.addMonitorLink(pair: .init(observerSessionID: endpoint.sessionID, targetSessionID: targetID, sourceScopeID: expiringScope?.id))
                guard case .added = added else {
                    XCTFail("Fixture link admission: \(added)")
                    throw CancellationError()
                }
                let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: endpoint.sessionID)
                let link = try XCTUnwrap(links.items.first)
                grant = .init(linkID: link.linkID, generation: link.generation)
                // Only the retention cases begin with a positive actual list. No fixture installs
                // a positive projection, expected definition, or route token.
                if !reusesConnection {
                    await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in tools.filter { $0.name != MCPWindowToolName.selfNoop } }
                }
                let catalogAttempt = observer.beginRunAttempt(source: "late-catalog initial provider route")
                defer { _ = observer.endRunAttempt(ifCurrent: catalogAttempt, source: "late-catalog fixture cleanup") }
                let origin = vm.runtimeHost
                let policyReceipt = await manager.installClientConnectionPolicy(
                    for: clientName, windowID: runRouteID, restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                    oneShot: true, reason: "late-catalog fixture", ttl: 60, tabID: observerTab, runID: runID,
                    additionalTools: reusesConnection ? AgentModeMCPPolicyInstaller.additionalTools(for: kind) : nil,
                    purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: false,
                    requiresExpectedAgentPID: true,
                    routingOwner: origin.route, originatingContextSource: origin.originatingContextSource
                )
                let registration = try XCTUnwrap(policyReceipt, "The initial catalog must belong to the exact host run")
                initialPolicy = registration
                await manager.setEnabled(true)
                let peerPID = getpid()
                await manager.registerExpectedAgentPID(peerPID, for: clientName, runID: runID, registration: registration)
                let initial = try await PersistentMCPTestEndpoint.make(label: "late-catalog-initial", networkManager: manager, clientName: clientName, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                transports.append(initial)
                await provider.attach(initial)
                let committed = await manager.isRunRouteAuthoritativelyCommitted(runID: runID, windowID: exactRouteID, tabID: observerTab, expectedAgentPID: peerPID, registration: registration)
                XCTAssertTrue(committed, "A retained offer starts on a PID-verified provider route, not debug admission")
                _ = try await provider.listTools()
                XCTAssertEqual(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer), reusesConnection)
                let initialOffer = await manager.debugRunCatalogProjection(for: runID)
                if retainedOffer == .registrationReplacement {
                    let prior = try XCTUnwrap(initialOffer)
                    let token = try XCTUnwrap(prior.routeToken)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    let before = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(before)
                    let registry = AppDomainRuntimeComposition.shared.runtime.toolRegistry
                    let scope = MCPDomainToolRegistrationScope.window(id: token.observerEndpoint.windowID)
                    let existing = await registry.resolve(toolName: MCPWindowToolName.selfNoop, scope: scope)
                    let resolved = try XCTUnwrap(existing)
                    let removed = await registry.unregister(resolved.handle)
                    XCTAssertEqual(removed, .removed)
                    let replacement = try await registry.register(
                        registrationID: MCPDomainToolRegistrationID(), scope: scope, bindings: [resolved.binding]
                    )
                    XCTAssertNotEqual(replacement, resolved.handle)
                    let after = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(after, "Identical tool bytes at a replacement registration are not the original offer")
                    _ = await registry.unregister(replacement)
                    await cleanup()
                    return
                }
                XCTAssertTrue(observer.endRunAttempt(ifCurrent: catalogAttempt, source: "late-catalog begin idle qualification"))
                observer.isPreparingInitialWorktree = true
                observer.oversight.autoWakeOnUpdates = true
                target.installRunID(UUID())
                _ = target.beginRunAttempt(source: "late-catalog ordinary cause")
                target.runState = .running
                target.appendItem(.assistant("ordinary cause", sequenceIndex: target.nextSequenceIndex))
                await vm.runService.test_publishNaturalCompletion(target)
                await bridge.test_settleTargetPublications()
                await bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
                let attempt = try XCTUnwrap(observer.oversight.pendingAutoWake)
                attempt.task?.cancel()
                await attempt.task?.value
                let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: attempt.wakeID)
                let early = try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkPromptClaim(for: observer, dispatchID: dispatchID))
                XCTAssertFalse(early.routineQuietCheckIn)
                observer.isPreparingInitialWorktree = false
                XCTAssertNotNil(vm.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: attempt.wakeID, endpoint: endpoint))
                if retainedOffer == .committedDeletion {
                    let prior = try XCTUnwrap(initialOffer)
                    let route = try XCTUnwrap(prior.routeToken)
                    XCTAssertNotNil(prior.returnedCatalog?[MCPWindowToolName.becomeOverseer])
                    let before = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(before)
                    XCTAssertNotNil(vm.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                    let registry = AgentSessionDeletionRegistry.shared
                    let oldCommit = registry.commitObserver
                    let oldChange = registry.changeObserver
                    let gate = TestReleaseFence(name: "committed deletion before authority cleanup")
                    defer {
                        gate.release()
                        registry.commitObserver = oldCommit
                        registry.changeObserver = oldChange
                    }
                    registry.commitObserver = { sessionID, origin, fileRemoved in
                        if sessionID == endpoint.sessionID { await gate.enterAndWait() }
                        await oldCommit?(sessionID, origin, fileRemoved)
                    }
                    // Begin notifies the existing eligibility audit normally; only commit cleanup
                    // waits at the gate. No file deletion is invoked.
                    let token = try registry.beginDurableDeletion(sessionID: endpoint.sessionID)
                    defer { registry.didFailDurableDeletion(token) }
                    let during = try await provider.listTools()
                    XCTAssertFalse(during.contains(MCPWindowToolName.selfNoop), "The canonical writer is already suspended during deletion")
                    let supportBeforeCommit = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(supportBeforeCommit)
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    let deletionInProgressRevision = ServerNetworkManager.catalogAdvertisementRevision
                    let deletion = Task { @MainActor in await registry.didCommitDurableDeletion(token) }
                    guard await gate.waitUntilEntered() else {
                        gate.release()
                        await deletion.value
                        throw CancellationError()
                    }
                    do {
                        XCTAssertTrue(registry.isPermanentlyDeleted(sessionID: endpoint.sessionID))
                        XCTAssertNil(vm.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                        let currentInputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                        let retained = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                        // Sample the independent physical fence before a fresh list can replace
                        // the observation. Acquisition admits ordinary owed work, not quiet permission.
                        let reserved = try XCTUnwrap(vm.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: dispatchID, observerSessionID: endpoint.sessionID))
                        XCTAssertFalse(reserved.routineQuietCheckIn)
                        let hintCurrent = vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer)
                        let acquired = vm.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: observer, dispatchID: dispatchID)
                        vm.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: observer, dispatchID: dispatchID)
                        XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, deletionInProgressRevision, "Commit must publish its own eligibility change before asynchronous cleanup")
                        XCTAssertFalse(retained, "A committed deletion cannot resurrect the earlier offer")
                        XCTAssertNotEqual(currentInputs, prior.offerInputs)
                        XCTAssertFalse(hintCurrent)
                        XCTAssertTrue(acquired, "Ordinary acquisition remains independent of quiet eligibility")
                        XCTAssertTrue(frames.userMessages.isEmpty)
                        XCTAssertTrue(codex.startedTurns.isEmpty)
                        let names = try await provider.listTools()
                        XCTAssertFalse(names.contains(MCPWindowToolName.becomeOverseer), "A fresh actual list must reflect the committed tombstone")
                        XCTAssertFalse(names.contains(MCPWindowToolName.selfNoop), "An existing outbound link does not bypass the suspended writer")
                        let linksAwaitingCleanup = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: endpoint.sessionID)
                        XCTAssertTrue(
                            linksAwaitingCleanup.items.contains { $0.linkID == link.linkID && $0.generation == link.generation },
                            "Absence from the catalog must precede cleanup of the original outbound link"
                        )
                        XCTAssertNotEqual(Set(names), try Set(XCTUnwrap(prior.returnedCatalog).keys))
                    } catch {
                        gate.release()
                        await deletion.value
                        throw error
                    }
                    gate.release()
                    await deletion.value
                    registry.commitObserver = oldCommit
                    registry.changeObserver = oldChange
                    await cleanup()
                    return
                }
                if retainedOffer == .failedDeletion {
                    let registry = AgentSessionDeletionRegistry.shared
                    let prior = try XCTUnwrap(initialOffer)
                    let route = try XCTUnwrap(prior.routeToken)
                    let supportBeforeBegin = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(supportBeforeBegin)
                    let before = ServerNetworkManager.catalogAdvertisementRevision
                    let token = try registry.beginDurableDeletion(sessionID: endpoint.sessionID)
                    defer { registry.didFailDurableDeletion(token) }
                    XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, before)
                    let oldSupport = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(oldSupport, "Beginning deletion changes bootstrap eligibility before cleanup")
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    let suspended = try await provider.listTools()
                    XCTAssertFalse(suspended.contains(MCPWindowToolName.selfNoop), "An actual list cannot renew an offer while the exact writer is suspended")
                    let inProgress = ServerNetworkManager.catalogAdvertisementRevision
                    registry.didFailDurableDeletion(token)
                    XCTAssertNil(registry.state(forSessionID: endpoint.sessionID))
                    XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, inProgress)
                    let afterFailure = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(afterFailure, "Failure restores eligibility but cannot resurrect the pre-deletion offer")
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    _ = try await provider.listTools()
                    XCTAssertTrue(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    XCTAssertTrue(frames.userMessages.isEmpty)
                    XCTAssertTrue(codex.startedTurns.isEmpty)
                    await cleanup()
                    return
                }
                // The real socket peer is XCTest, while the controlled Claude transport writes
                // to a frame recorder. Supply the already committed process proof to the lease;
                // ordinary transfer still validates PID, policy, connection and new attempt.
                @MainActor
                final class TransferListFlag {
                    var observed = false
                }
                let transferListFlag = TransferListFlag()
                if retainedOffer == .benignTransferList {
                    origin.route.test_afterProcessConnectionTransfer = { [weak route = origin.route] _ in
                        route?.test_afterProcessConnectionTransfer = nil
                        // MainActor transferred route ownership to successor before ServerNetworkManager
                        // updates actor registration, so this same-socket list sees shapingRoute == nil.
                        let tools = try? await provider.listTools()
                        XCTAssertNotNil(tools, "Route-less list during benign process transfer must succeed")
                        XCTAssertFalse(tools?.contains(MCPWindowToolName.selfNoop) == true)
                        transferListFlag.observed = true
                    }
                }
                if reusesConnection, retainedOffer != .reconnect {
                    origin.route.test_existingProcessForBootstrap = { spec in
                        guard spec.runID == runID, spec.windowID == exactRouteID, spec.tabID == observerTab,
                              await manager.isRunRouteAuthoritativelyCommitted(runID: runID, windowID: exactRouteID, tabID: observerTab, expectedAgentPID: peerPID, registration: registration)
                        else { return nil }
                        return .init(receipt: registration, pid: peerPID)
                    }
                }
                origin.route.test_afterExpectedPIDPolicyArmed = { spec, registration in
                    guard let name = spec.clientName else { return false }
                    await manager.registerExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                    if let retainedOffer {
                        if retainedOffer == .benign || retainedOffer == .expiry {
                            let currentInputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                            XCTAssertEqual(initialOffer?.offerInputs, currentInputs, "Only a semantically benign renewal may retain an offer")
                        }
                        let prior = try? XCTUnwrap(initialOffer)
                        if retainedOffer == .mismatchedIngress {
                            // Model a captured token just before rebinding, with colliding per-session
                            // revision values. Actual definitions still come from the real socket list.
                            await manager.debugSetCatalogOfferRouteForTesting { route in
                                guard let route else { return nil }
                                let endpoint = route.observerEndpoint
                                return .init(
                                    runID: route.runID,
                                    observerEndpoint: .init(
                                        windowID: endpoint.windowID, workspaceID: endpoint.workspaceID,
                                        tabID: endpoint.tabID, sessionID: endpoint.sessionID,
                                        persistentBindingGeneration: UUID(),
                                        bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                                    ),
                                    connectionID: route.connectionID,
                                    routingAuthorityGeneration: route.routingAuthorityGeneration,
                                    connectionLifecycleGeneration: route.connectionLifecycleGeneration
                                )
                            }
                        }
                        if retainedOffer == .availabilityABA {
                            ToolAvailabilityStore.shared.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.selfNoop)
                        }
                        if retainedOffer == .absentThenFresh || retainedOffer == .reconnect {
                            await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in tools.filter { $0.name != MCPWindowToolName.selfNoop } }
                        } else if retainedOffer == .ambiguous {
                            await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in
                                tools + tools.filter { $0.name == MCPWindowToolName.selfNoop }
                            }
                        }
                        do {
                            if retainedOffer == .benign, let prior, let token = prior.routeToken {
                                let registry = AppDomainRuntimeComposition.shared.runtime.toolRegistry
                                let existing = await registry.resolve(toolName: MCPWindowToolName.agentSessionLink, scope: .window(id: token.observerEndpoint.windowID))
                                let binding = try XCTUnwrap(existing?.binding)
                                let unrelated = try await registry.registerWithResult(
                                    registrationID: MCPDomainToolRegistrationID(), scope: .window(id: Int.max), bindings: [binding]
                                )
                                _ = await registry.unregister(unrelated.handle)
                                try await Self.churnUnrelatedLinks(around: token.observerEndpoint)
                                let inputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                                XCTAssertNotEqual(inputs?.registryRevision, prior.offerInputs?.registryRevision)
                                XCTAssertNotEqual(inputs?.outboundRevision, prior.offerInputs?.outboundRevision)
                                XCTAssertNotEqual(inputs?.inboundRevision, prior.offerInputs?.inboundRevision)
                                let retained = await manager.hasCurrentReturnedTool(
                                    AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: prior.projectionRevision
                                )
                                XCTAssertTrue(retained, "Unrelated window and link churn must not invalidate a direct offer on this socket")
                            }
                            if retainedOffer == .reconnect {
                                let next = try await PersistentMCPTestEndpoint.make(label: "retained-offer-reconnect", networkManager: manager, clientName: name, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                                transports.append(next)
                                await provider.attach(next)
                            }
                            if retainedOffer == .absentThenFresh || retainedOffer == .reconnect || retainedOffer == .ambiguous || retainedOffer == .mismatchedIngress {
                                _ = try await provider.listTools()
                            }
                            await manager.debugSetCatalogOfferRouteForTesting(nil)
                            if retainedOffer == .mismatchedIngress {
                                let captured = await manager.debugRunCatalogProjection(for: runID)
                                XCTAssertNil(captured?.returnedCatalog, "A list must not associate another binding's barriers or expiry with its shaped response")
                            }
                            if let prior, let token = prior.routeToken, retainedOffer != .benign, retainedOffer != .expiry {
                                let oldSupport = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: prior.projectionRevision)
                                XCTAssertFalse(oldSupport, "A later absent/ambiguous list, reconnect or producer ABA cannot reuse a positive predecessor")
                            }
                            if retainedOffer == .benignTransferList {
                                XCTAssertTrue(transferListFlag.observed, "Expected route-less list during process transfer window")
                                XCTAssertEqual(prior?.selfNoopFence?.live(at: Date()), false)
                                XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                            }
                            if retainedOffer == .absentThenFresh {
                                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                                let absentProjection = await manager.debugRunCatalogProjection(for: runID)
                                let absent = try XCTUnwrap(absentProjection)
                                let token = try XCTUnwrap(absent.routeToken)
                                let restoredWithoutList = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: absent.projectionRevision)
                                XCTAssertFalse(restoredWithoutList, "Restored expected presence is not a returned offer")
                                _ = try await provider.listTools()
                            }
                        } catch {
                            XCTFail("Retention edge fixture failed: \(error)")
                        }
                        return await manager.isRunRouteAuthoritativelyCommitted(runID: spec.runID, windowID: spec.windowID, tabID: spec.tabID, expectedAgentPID: peerPID, registration: registration)
                    }
                    if catalogBeforeSend {
                        await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    }
                    do {
                        let next = try await PersistentMCPTestEndpoint.make(label: "late-catalog-current-policy", networkManager: manager, clientName: name, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                        transports.append(next)
                        await provider.attach(next)
                        _ = try await provider.listTools()
                        try await Self.assertReturnedDeclaration(runID: spec.runID, expected: catalogBeforeSend)
                        let committed = await manager.isRunRouteAuthoritativelyCommitted(runID: spec.runID, windowID: spec.windowID, tabID: spec.tabID, expectedAgentPID: getpid(), registration: registration)
                        await manager.clearExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                        return committed
                    } catch {
                        XCTFail("Actual startup catalog failed: \(error)")
                        await manager.clearExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                        return false
                    }
                }
                defer {
                    origin.route.test_existingProcessForBootstrap = nil
                    origin.route.test_afterExpectedPIDPolicyArmed = nil
                    origin.route.test_afterProcessConnectionTransfer = nil
                }
                if kind == .claudeCode {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    let config = ClaudeCodeAgentConfig.discovery(commandName: "/usr/bin/false", runtimeVariant: .standard)
                    let controller = ClaudeNativeProcessSessionController(host: ClaudeNativeSessionAppHost(), runID: runID, tabID: observerTab, windowID: exactRouteID, workspacePath: nil, config: config)
                    native = controller
                    await controller.test_installConfigurationTransport(initialized: reusesConnection, controlRequest: { _ in ["session_id": "late-catalog-claude"] }, write: { frames.append($0) })
                    let runtimeConfig = ClaudeCompatiblePluginBridge.runtimeConfig(from: config, mode: .agentMode)
                    observer.claudeController = ClaudeCompatibleNativeSessionAdapter(runtimeConfig: runtimeConfig, routingIdentity: (runID, exactRouteID)) { controller }
                    let binding = vm.providerBindingService
                    let runtime = ClaudeControllerLaunchPolicy.resolve(permissionMode: binding.runtimePermission(for: kind, profile: observer.permissionProfile).claudePermissionMode, profile: observer.permissionProfile, defaults: binding.preferences.defaults, securePermissions: binding.preferences.securePermissions)
                    let permission = ClaudeAgentToolPreferences.resolvePermissionMode(requestedMode: runtime.permissionMode ?? observer.permissionProfile.claudePermissionMode, agentKind: kind, selectedModelRaw: observer.selectedModelRaw, unsupportedAutoFallback: .autoApproveEdits)
                    try vm.test_claudeCoordinator.test_setControllerLaunchSettings(.init(runtimeVariant: .standard, workspacePath: vm.effectiveWorkspacePath(for: observer), permissionMode: permission.effectiveMode, allowNativeBashTool: runtime.allowNativeBashTool, mcpStrictMode: runtime.mcpStrictMode), for: observer)
                } else {
                    window.apiSettingsViewModel.isCodexConnected = true
                    codex.expectRouting(runID: runID, routeID: exactRouteID, owner: origin.route)
                    observer.codexController = codex
                    observer.codexNeedsReconnect = true
                    observer.codexControllerPermissionProfile = observer.permissionProfile
                    observer.codexControllerTaskLabelKind = observer.mcpControlContext?.taskLabelKind
                    observer.codexControllerWorkspacePaths = try vm.codexRuntimeWorkspacePaths(for: observer)
                    observer.codexControllerFeatureState = .init(computerUseEnabled: false, goalSupportEnabled: CodexGoalSupport.isEnabled, reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled, memoriesEnabled: CodexMemories.isEnabled, capabilities: vm.providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: observer.isMCPRelated))
                }
                let outcome = AgentRunStartOutcomeRecorder()
                await vm.startAgentRun(tabID: observerTab, initialMessage: "", directStartOptions: .laneUpdate(wakeID: attempt.wakeID), startOutcome: outcome)
                XCTAssertEqual(outcome.outcome, .accepted)
                try await AsyncTestWait.waitUntil("one real runner physical input") { kind == .claudeCode ? !frames.userMessages.isEmpty : !codex.startedTurns.isEmpty }
                let sent = kind == .claudeCode ? frames.userMessages : codex.startedTurns
                if retainedOffer == .benign || retainedOffer == .expiry {
                    let retained = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(retained?.routeToken, initialOffer?.routeToken, "Renewal must not relabel the actual offer as a newer-generation list")
                    XCTAssertEqual(retained?.projectionRevision, initialOffer?.projectionRevision, "No re-list or replacement observation was manufactured")
                    XCTAssertEqual(transports.count, 1, "The initialized Claude process keeps its original socket")
                    if retainedOffer == .expiry {
                        let bound = try XCTUnwrap(expiringScope?.grant.guardrails.expiresAt)
                        XCTAssertEqual(retained?.offerExpiresAt, bound)
                        XCTAssertTrue(try XCTUnwrap(retained).hasUnchangedOffer(at: bound.addingTimeInterval(-0.001)))
                        XCTAssertFalse(try XCTUnwrap(retained).hasUnchangedOffer(at: bound), "The same offer becomes negative at the captured consent expiry, without any timer or mutation")
                    }
                }
                XCTAssertEqual(sent.count, 1)
                let sentText = try XCTUnwrap(sent.first)
                XCTAssertEqual(sentText.contains("Nothing needed? Call self_noop, then reply briefly."), catalogBeforeSend && kind == .claudeCode)
                XCTAssertEqual(sentText.contains("Nothing needed? Call self_noop."), catalogBeforeSend && kind == .codexExec)
                let owner = try XCTUnwrap(observer.activeRunOwnership)
                XCTAssertEqual(observer.quietLedger.routineWakeID(owner: owner) == attempt.wakeID, catalogBeforeSend)
                XCTAssertEqual(observer.quietLedger.hasOrdinaryOccurrence(owner: owner), !catalogBeforeSend)
                if !catalogBeforeSend {
                    await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    let afterSendTools = try await provider.listTools()
                    XCTAssertTrue(afterSendTools.contains(MCPWindowToolName.selfNoop))
                    if retainedOffer == .benignTransferList {
                        let resolvedFresh = await manager.debugRunCatalogProjection(for: runID)
                        let fresh = try XCTUnwrap(resolvedFresh)
                        let freshRoute = try XCTUnwrap(fresh.routeToken)
                        let freshValid = await manager.hasCurrentReturnedTool(
                            AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition,
                            routeToken: freshRoute, projectionRevision: fresh.projectionRevision
                        )
                        XCTAssertTrue(freshValid, "A fresh positive list after transfer must restore self_noop proof")
                    }
                    XCTAssertNil(observer.quietLedger.routineWakeID(owner: owner), "Post-send evidence never upgrades the attempt")
                    XCTAssertTrue(observer.quietLedger.hasOrdinaryOccurrence(owner: owner))
                }
                // Both providers acknowledge the owed batch; no routine debt remains.
                await bridge.test_settleTargetPublications()
                await bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
                let remaining = vm.agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID]
                XCTAssertFalse(remaining?.entries.contains { $0.isRoutineWakeEligible } ?? false)
                XCTAssertTrue(observer.liveItemIDs.contains(attempt.wakeID))
                XCTAssertEqual(kind == .claudeCode ? frames.userMessages.count : codex.startedTurns.count, 1)
                if let expiringScope {
                    let retainedSample = await manager.debugRunCatalogProjection(for: runID)
                    let retained = try XCTUnwrap(retainedSample)
                    let token = try XCTUnwrap(retained.routeToken)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    let before = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: retained.projectionRevision)
                    XCTAssertTrue(before)
                    // Withdraw live consent before asynchronous link-row cleanup.
                    bridge.delegationScopes.linkConsent.replace([])
                    defer { bridge.delegationScopes.linkConsent.replace([expiringScope.grant]) }
                    let after = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: retained.projectionRevision)
                    XCTAssertFalse(after, "A matching offer cannot outlive its last outbound consent")
                    let unchanged = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(unchanged?.projectionRevision, retained.projectionRevision)
                }
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }

        private static func churnUnrelatedLinks(around endpoint: DomainAgentSessionLinkEndpointIdentity) async throws {
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let unrelated = DomainAgentSessionLinkEndpointIdentity(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: endpoint.bindingTransitionGeneration
            )
            for (observer, target) in [(endpoint, unrelated), (unrelated, endpoint)] {
                guard case let .reserved(reservation, _) = await authority.reserveLink(observer: observer, target: target) else {
                    XCTFail("Could not reserve unrelated link")
                    throw CancellationError()
                }
                let snapshot = DomainAgentSessionObservationSnapshot(
                    sessionID: target.sessionID, displayName: "Unrelated link fixture", providerDisplayName: nil,
                    status: .running, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1)
                )
                _ = await authority.activateLink(reservation: reservation, initialSnapshot: snapshot, sourcePublicationSequence: 0)
                guard case .revoked = await authority.revoke(linkID: reservation.linkID, generation: reservation.generation, reason: .userRequested) else {
                    XCTFail("Could not retire unrelated link")
                    throw CancellationError()
                }
            }
        }

        private static func assertReturnedDeclaration(runID: UUID, expected: Bool) async throws {
            let manager = ServerNetworkManager.shared
            let observed = await manager.debugRunCatalogProjection(for: runID)
            let projection = try XCTUnwrap(observed)
            let route = try XCTUnwrap(projection.routeToken)
            let returned = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: projection.projectionRevision)
            XCTAssertEqual(returned, expected, "The real startup socket, not a supplied readiness result, establishes support")
        }

        private final class WrittenFrames: @unchecked Sendable {
            private let lock = NSLock()
            private var frames: [Data] = []
            func append(_ data: Data) {
                lock.withLock { frames.append(data) }
            }

            var userMessages: [String] {
                lock.withLock { frames }.compactMap { data in
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["type"] as? String == "user", let message = object["message"] as? [String: Any] else { return nil }
                    let content = message["content"] as? [[String: Any]]
                    return content?.compactMap { $0["text"] as? String }.joined()
                }
            }
        }
    }

    @MainActor
    final class MCPDeferredSelfNoopOfferTests: XCTestCase {
        private func withVerifiedAntigravityWarmRun(
            _ body: (
                ServerNetworkManager,
                AgentTabSession,
                AgentSessionRuntimeHost,
                PersistentMCPTestEndpoint,
                MCPRunRoutingCleanupReceipt,
                AgentSessionLinkRunCatalogRouteToken
            ) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let mcpFixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = mcpFixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                var preparedEndpoint: PersistentMCPTestEndpoint?
                var preparedReceipt: MCPRunRoutingCleanupReceipt?
                let cleanup: @MainActor () async -> Void = {
                    await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: nil, outbound: nil)
                    if let preparedReceipt {
                        await manager.cleanupRunRoutingState(ownedBy: preparedReceipt)
                    }
                    if let preparedEndpoint {
                        preparedEndpoint.client.close()
                        await preparedEndpoint.connectionManager.stop()
                        await manager.debugRemoveConnection(preparedEndpoint.connectionID)
                        await manager.debugClearPersistedRoutingState(for: preparedEndpoint.clientName)
                    }
                    await manager.setEnabled(wasEnabled)
                    await mcpFixture.cleanup()
                }
                do {
                    let context = mcpFixture.contextA
                    let window = context.window
                    var configured = try XCTUnwrap(window.workspaceManager.workspace(withID: context.workspaceID))
                    let tabIndex = try XCTUnwrap(configured.composeTabs.firstIndex { $0.id == context.tabID })
                    let sessionID = UUID()
                    configured.composeTabs[tabIndex].activeAgentSessionID = sessionID
                    let name = configured.composeTabs[tabIndex].name
                    let workspace = try await mcpFixture.commitCanonicalAgentWorkspace(configured, in: context)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: context.tabID,
                        name: name, agentKind: AgentProviderKind.antigravity.rawValue,
                        autoEditEnabled: false, autoWakeOnOversightUpdates: false
                    ), for: workspace)
                    await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "MCPDeferredSelfNoopOfferTests")
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: context.tabID, expectedWorkspaceID: workspace.id)
                    let host = vm.runtimeHost
                    let runID = UUID()
                    session.installRunID(runID)
                    _ = session.beginRunAttempt(source: "deferred self_noop origin")
                    session.runState = .running
                    WindowStatesManager.shared.attachAgentSessionLinkBridge()
                    let clientName = "antigravity-client"
                    let installed = await manager.installClientConnectionPolicy(
                        for: clientName, windowID: host.routeID, restrictedTools: [],
                        reason: "Deferred self_noop fixture", ttl: 60,
                        tabID: context.tabID, runID: runID, additionalTools: [], purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true, requiresExpectedAgentPID: true,
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(installed)
                    preparedReceipt = receipt
                    await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: receipt)
                    let endpoint = try await PersistentMCPTestEndpoint.make(
                        label: "deferred-self-noop", networkManager: manager, clientName: clientName,
                        useProductionAgentAdmission: true, verifyHelper: true,
                        requiredToolNames: [MCPWindowToolName.sessionAdmin, MCPWindowToolName.readFile]
                    )
                    preparedEndpoint = endpoint
                    let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let route = try XCTUnwrap(resolvedRoute)
                    await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                        anyActive: [route.observerEndpoint], outbound: [route.observerEndpoint]
                    )
                    _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    try await body(manager, session, host, endpoint, receipt, route)
                    await cleanup()
                } catch {
                    await cleanup()
                    throw error
                }
            }
        }

        func testDeferredSelfNoopSurvivesConsecutiveWarmRenewalsWithoutSynthesizingFamilyReadiness() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, initialRoute in
                let runID = try XCTUnwrap(session.runID)
                let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                let firstProjection = await manager.debugRunCatalogProjection(for: runID)
                let p1 = try XCTUnwrap(firstProjection)
                let firstValid = await manager.hasCurrentReturnedTool(definition, routeToken: initialRoute, projectionRevision: p1.projectionRevision)
                XCTAssertTrue(firstValid)

                // Complete Turn 1 and capture deferred transport + self_noop offer.
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "deferred turn 1 complete"))
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                // Turn 2 and Turn 3: consecutive warm renewals without any client tools/list.
                var previousReceipt = initialReceipt
                for turn in 2 ... 3 {
                    _ = session.beginRunAttempt(source: "deferred turn \(turn)")
                    session.runState = .running
                    let capturedPrevious = previousReceipt
                    let lease = MCPBootstrapLease(
                        spec: .init(
                            runID: runID, gateID: UUID(), windowID: host.routeID,
                            tabID: session.tabID, clientName: endpoint.clientName,
                            restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                            purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        ),
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                        processRegistrationProvider: { .init(receipt: capturedPrevious, pid: getpid()) }
                    )
                    let acquired = await lease.acquire()
                    XCTAssertTrue(acquired, "turn \(turn) should reuse warm socket")
                    let currentRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let route = try XCTUnwrap(currentRoute)
                    XCTAssertTrue(route.hasSameClientIncarnation(as: initialRoute), "turn \(turn)")
                    let currentProjection = await manager.debugRunCatalogProjection(for: runID)
                    let projection = try XCTUnwrap(currentProjection, "turn \(turn) should restore deferred self_noop offer")
                    XCTAssertNil(projection.hasAgentSessionLink, "deferred self_noop must never synthesize family readiness")
                    let hasSelfNoop = await manager.hasCurrentReturnedTool(definition, routeToken: route, projectionRevision: projection.projectionRevision)
                    XCTAssertTrue(hasSelfNoop, "turn \(turn) must prove deferred self_noop offer")
                    let currentReceipt = await manager.runPolicyStateByRunID[runID]?.cleanupReceipt
                    previousReceipt = try XCTUnwrap(currentReceipt)
                    session.runState = .completed
                    XCTAssertTrue(session.endCurrentRunAttempt(source: "deferred turn \(turn) complete"))
                    if turn == 2 {
                        await lease.cleanupDeferredRouting(completedTurn: true)
                    } else {
                        await lease.cancelAndCleanup()
                    }
                }
            }
        }

        func testDeferredSelfNoopRejectsRoutelessListRestrictionChangeAndFailedTurn() async throws {
            for variant in ["routeless-list", "restricted", "failed-turn"] {
                try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                    let runID = try XCTUnwrap(session.runID)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    session.runState = .completed
                    XCTAssertTrue(session.endCurrentRunAttempt(source: "deferred negative origin \(variant)"))
                    await manager.cleanupRunRoutingState(
                        ownedBy: initialReceipt,
                        completedDeferredTurn: variant != "failed-turn"
                    )
                    if variant == "routeless-list" {
                        // A tools/list during the route-less gap replaces the client's prior list receipt.
                        _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    }
                    _ = session.beginRunAttempt(source: "deferred negative successor \(variant)")
                    session.runState = .running
                    let lease = MCPBootstrapLease(
                        spec: .init(
                            runID: runID, gateID: UUID(), windowID: host.routeID,
                            tabID: session.tabID, clientName: endpoint.clientName,
                            restrictedTools: variant == "restricted" ? [MCPWindowToolName.selfNoop] : [],
                            additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                            purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        ),
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                        processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                    )
                    if variant == "failed-turn" {
                        let retained = await manager.deferredTransports[runID] != nil
                        XCTAssertFalse(retained, "Failed turn must discard deferred transport immediately")
                        await lease.cancelAndCleanup()
                        return
                    }
                    let acquired = await lease.acquire()
                    XCTAssertTrue(acquired, variant)
                    let currentProjection = await manager.debugRunCatalogProjection(for: runID)
                    if let projection = currentProjection, let route = projection.routeToken {
                        let valid = await manager.hasCurrentReturnedTool(definition, routeToken: route, projectionRevision: projection.projectionRevision)
                        XCTAssertFalse(valid, "Deferred self_noop must not survive \(variant)")
                    }
                    await lease.cancelAndCleanup()
                }
            }
        }

        private final class ListChangedRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            private let expectations: [XCTestExpectation]

            init(expectations: [XCTestExpectation]) {
                self.expectations = expectations
            }

            func record(_ data: Data) {
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["method"] as? String == "notifications/tools/list_changed",
                      object["id"] == nil
                else { return }
                let index: Int? = lock.withLock {
                    let current = count
                    count += 1
                    return current < expectations.count ? current : nil
                }
                if let index { expectations[index].fulfill() }
            }
        }

        func testDeferredSelfNoopInvalidatedByOverlappingRoutelessListDuringWarmRenewal() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, initialRoute in
                let runID = try XCTUnwrap(session.runID)
                let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "deferred overlapping origin"))
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                _ = session.beginRunAttempt(source: "deferred overlapping successor")
                session.runState = .running
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: runID, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )

                let routelessGate = MCPExecutionIgnoringCancellationGate()
                let enteredRouteless = expectation(description: "route-less tools/list sampled nil route before completion")
                let acquireRelist = expectation(description: "warm renewal emitted tools/list_changed")
                let invalidationRelist = expectation(description: "invalidation emitted follow-up tools/list_changed")
                let recorder = ListChangedRecorder(expectations: [acquireRelist, invalidationRelist])
                endpoint.client.observeNotifications { recorder.record($0) }
                await manager.debugSuspendNextPendingPolicyRouteInstallation()
                await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID) {
                    enteredRouteless.fulfill()
                    await routelessGate.enterAndWait()
                }
                let acquireTask = Task { await lease.acquire() }
                var listTask: Task<PersistentMCPTestRPCResponse, Error>?
                do {
                    // Pause warm renewal after runID is bound on the socket, before route installation commits.
                    try await AsyncTestWait.waitUntil("pending policy route installation suspended") {
                        await manager.debugIsPendingPolicyRouteInstallationSuspended()
                    }
                    // Start a tools/list in the pre-route window; it shapes without self_noop and parks at routelessGate.
                    let client = endpoint.client
                    listTask = Task { try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5) }
                    await fulfillment(of: [enteredRouteless], timeout: 5)

                    // Resume warm renewal: it installs the route and restores the Turn-1 receipt-backed self_noop offer.
                    await manager.debugResumePendingPolicyRouteInstallation()
                    let acquired = await acquireTask.value
                    XCTAssertTrue(acquired)
                    await fulfillment(of: [acquireRelist], timeout: 5)

                    let resolvedRestoredRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let restoredRoute = try XCTUnwrap(resolvedRestoredRoute)
                    XCTAssertTrue(restoredRoute.hasSameClientIncarnation(as: initialRoute))
                    let resolvedRestoredProjection = await manager.debugRunCatalogProjection(for: runID)
                    let restoredProjection = try XCTUnwrap(resolvedRestoredProjection)
                    let validBeforeLateList = await manager.hasCurrentReturnedTool(
                        definition, routeToken: restoredRoute, projectionRevision: restoredProjection.projectionRevision
                    )
                    XCTAssertTrue(validBeforeLateList, "Restored deferred self_noop should be live before late route-less list finishes")
                    XCTAssertEqual(restoredProjection.selfNoopFence?.live(at: Date()), true)

                    // Release the late pre-route tools/list: its completion must synchronously invalidate the restored offer and fence.
                    await routelessGate.release()
                    let pendingListTask = try XCTUnwrap(listTask)
                    let listResponse = try await pendingListTask.value
                    let rpcObject = try MCPExportWatchdogIntegrationTests.responseObject(from: listResponse)
                    let rpcResult = try XCTUnwrap(rpcObject["result"] as? [String: Any])
                    let rpcTools = try XCTUnwrap(rpcResult["tools"] as? [[String: Any]])
                    XCTAssertFalse(rpcTools.contains { ($0["name"] as? String) == MCPWindowToolName.selfNoop })
                    await fulfillment(of: [invalidationRelist], timeout: 5)

                    XCTAssertEqual(restoredProjection.selfNoopFence?.live(at: Date()), false)
                    let validForRestored = await manager.hasCurrentReturnedTool(
                        definition, routeToken: restoredRoute, projectionRevision: restoredProjection.projectionRevision
                    )
                    XCTAssertFalse(validForRestored, "Restored deferred self_noop offer must not survive late route-less tools/list")

                    let resolvedAfterProjection = await manager.debugRunCatalogProjection(for: runID)
                    let afterProjection = try XCTUnwrap(resolvedAfterProjection)
                    XCTAssertGreaterThan(afterProjection.projectionRevision, restoredProjection.projectionRevision)
                    XCTAssertNil(afterProjection.returnedSelfNoop)
                    let validAfter = await manager.hasCurrentReturnedTool(
                        definition, routeToken: restoredRoute, projectionRevision: afterProjection.projectionRevision
                    )
                    XCTAssertFalse(validAfter)
                    try await AsyncTestWait.waitUntil("MainActor mirror observes invalidated deferred self_noop") {
                        await MainActor.run {
                            host.scope.linkExecution?.selfNoopHintIsCurrent(for: session) == false
                        }
                    }
                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await lease.cancelAndCleanup()
                } catch {
                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await manager.debugResumePendingPolicyRouteInstallation()
                    await routelessGate.release()
                    _ = await acquireTask.value
                    _ = try? await listTask?.value
                    await lease.cancelAndCleanup()
                    throw error
                }
            }
        }

        func testPreRouteListRejectedWhenNewerCompleteListLandedOnSameSocket() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                let runID = try XCTUnwrap(session.runID)
                let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "newer completeList origin"))
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                _ = session.beginRunAttempt(source: "newer completeList successor")
                session.runState = .running
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: runID, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )

                let routelessGate = MCPExecutionIgnoringCancellationGate()
                let enteredRouteless = expectation(description: "stale pre-route list parked before completion")
                await manager.debugSuspendNextPendingPolicyRouteInstallation()
                await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID) {
                    enteredRouteless.fulfill()
                    await routelessGate.enterAndWait()
                }
                let acquireTask = Task { await lease.acquire() }
                var staleListTask: Task<PersistentMCPTestRPCResponse, Error>?
                do {
                    try await AsyncTestWait.waitUntil("pending policy route installation suspended") {
                        await manager.debugIsPendingPolicyRouteInstallationSuspended()
                    }
                    let client = endpoint.client
                    staleListTask = Task { try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5) }
                    await fulfillment(of: [enteredRouteless], timeout: 5)

                    await manager.debugResumePendingPolicyRouteInstallation()
                    let acquired = await acquireTask.value
                    XCTAssertTrue(acquired)

                    // A fresh routed tools/list now commits a newer .completeList with self_noop on the same socket.
                    let freshResponse = try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    let freshObject = try MCPExportWatchdogIntegrationTests.responseObject(from: freshResponse)
                    let freshResult = try XCTUnwrap(freshObject["result"] as? [String: Any])
                    let freshTools = try XCTUnwrap(freshResult["tools"] as? [[String: Any]])
                    XCTAssertTrue(freshTools.contains { ($0["name"] as? String) == MCPWindowToolName.selfNoop })

                    let resolvedFreshRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let freshRoute = try XCTUnwrap(resolvedFreshRoute)
                    let resolvedFreshProjection = await manager.debugRunCatalogProjection(for: runID)
                    let freshProjection = try XCTUnwrap(resolvedFreshProjection)

                    // Releasing the stale pre-route list must reject it without clobbering the newer .completeList offer.
                    await routelessGate.release()
                    let pendingStaleTask = try XCTUnwrap(staleListTask)
                    let staleResponse = try await pendingStaleTask.value
                    let staleObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(staleResponse.rawJSON.utf8)) as? [String: Any])
                    XCTAssertNil(staleObject["result"])
                    let staleError = try XCTUnwrap(staleObject["error"] as? [String: Any])
                    XCTAssertTrue((staleError["message"] as? String)?.contains("Tool catalog not ready. Please retry.") == true)

                    XCTAssertEqual(freshProjection.selfNoopFence?.live(at: Date()), true)
                    let freshStillValid = await manager.hasCurrentReturnedTool(
                        definition, routeToken: freshRoute, projectionRevision: freshProjection.projectionRevision
                    )
                    XCTAssertTrue(freshStillValid, "Rejected pre-route list must preserve newer .completeList offer")

                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await lease.cancelAndCleanup()
                } catch {
                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await manager.debugResumePendingPolicyRouteInstallation()
                    await routelessGate.release()
                    _ = await acquireTask.value
                    _ = try? await staleListTask?.value
                    await lease.cancelAndCleanup()
                    throw error
                }
            }
        }

        func testWarmAntigravityRoutineWakeReceivesSelfNoopCueAndSealsQuietlyAcrossUnrelatedChurn() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, initialRoute in
                let runID = try XCTUnwrap(session.runID)
                let runtime = try XCTUnwrap(host.scope.linkExecution)
                let observerEndpoint = initialRoute.observerEndpoint
                let unrelatedSessionID = UUID()

                // Seed Turn 1's live warm ACP controller and ordinary baseline turn before unrelated session/lane churn.
                let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: "/usr/bin/false")
                provider.usesDefaultNormalizer = true
                let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: "warm", attachments: [], taskLabelKind: nil)
                let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
                session.acpController = controller
                session.appendItem(.user("Turn 1 task", sequenceIndex: session.nextSequenceIndex))
                session.appendItem(.assistant("Turn 1 complete", sequenceIndex: session.nextSequenceIndex))
                let targetSessionID = UUID()
                let targetEndpoint = DomainAgentSessionLinkEndpointIdentity(
                    windowID: observerEndpoint.windowID, workspaceID: observerEndpoint.workspaceID,
                    tabID: UUID(), sessionID: targetSessionID,
                    persistentBindingGeneration: UUID(), bindingTransitionGeneration: 0
                )
                let linkRef = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
                let inventory = AgentSessionLinkPromptInventory(
                    observerSessionID: observerEndpoint.sessionID,
                    linkSetRevision: 1,
                    items: [.init(
                        targetSessionID: targetSessionID,
                        displayName: "Worker Lane",
                        capabilityNames: ["manage", "poll", "read", "send_when_idle", "wait"],
                        reference: linkRef
                    )]
                )
                runtime.agentSessionLinkPublishPromptInventory(inventory, to: observerEndpoint)
                session.oversight.autoWakeOnUpdates = true

                // Unrelated sessions hydrating, spawning lanes, or completing discovery during Turn 1
                // advance the global catalogAdvertisementRevision, but must not invalidate this session's offer.
                let revBeforeTurn1Churn = ServerNetworkManager.catalogAdvertisementRevision
                let sessionRevBefore = ServerNetworkManager.sessionCatalogAdvertisementRevision(for: observerEndpoint.sessionID)
                AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: unrelatedSessionID)
                AgentRuntimeCatalogAdvertisementSignal.didChange(sessionID: unrelatedSessionID)
                ServerNetworkManager.catalogAdvertisementDidChange(forSessionIDs: [unrelatedSessionID])
                AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: nil)
                XCTAssertGreaterThan(ServerNetworkManager.catalogAdvertisementRevision, revBeforeTurn1Churn)
                XCTAssertEqual(ServerNetworkManager.sessionCatalogAdvertisementRevision(for: observerEndpoint.sessionID), sessionRevBefore)

                // Turn 1 completes -> retirement publishes catalog=unknown on MainActor while capturing deferred self_noop.
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "warm antigravity turn 1 complete"))
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .manualRefresh)
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)
                XCTAssertFalse(runtime.selfNoopHintIsCurrent(for: session), "Turn 1 retirement must drop MainActor self_noop hint")
                let capturedDeferred = await manager.deferredTransports[runID]
                XCTAssertNotNil(capturedDeferred?.selfNoop, "Unrelated session churn during Turn 1 must not drop deferred self_noop offer")

                // Unrelated session/lane churn during the idle gap between Turn 1 and Turn 2.
                let revBeforeIdleChurn = ServerNetworkManager.catalogAdvertisementRevision
                AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: UUID())
                ServerNetworkManager.catalogAdvertisementDidChange(forSessionIDs: [UUID(), UUID()])
                AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: nil)
                XCTAssertGreaterThan(ServerNetworkManager.catalogAdvertisementRevision, revBeforeIdleChurn)
                XCTAssertEqual(ServerNetworkManager.sessionCatalogAdvertisementRevision(for: observerEndpoint.sessionID), sessionRevBefore)

                // A routine status update arrives while idle and reserves an Auto-wake BEFORE Turn 2 lease renewal.
                let passive = AgentSessionLinkPassiveStatusNotices.Snapshot(
                    observerEndpoint: observerEndpoint,
                    queueEpoch: UUID(),
                    queueRevision: 1,
                    linkSetRevision: 1,
                    isEnabled: true,
                    isDeliverable: true,
                    entries: [.init(
                        reference: linkRef,
                        targetEndpoint: targetEndpoint,
                        targetSessionID: targetSessionID,
                        displayName: "Worker Lane",
                        fromStatus: .running,
                        toStatus: .idle,
                        changeSequence: 1
                    )],
                    attentionRequests: [],
                    overseerMessages: [],
                    unacknowledgedOverflowCount: 0,
                    overflowProduced: 0,
                    autoWakeLanes: [.init(
                        reference: linkRef,
                        targetEndpoint: targetEndpoint,
                        targetSessionID: targetSessionID,
                        isEffectivelySelected: true
                    )]
                )
                runtime.agentSessionLinkPublishPassiveStatusNotices(passive, to: observerEndpoint)
                let attempt = try XCTUnwrap(session.oversight.pendingAutoWake)
                attempt.task?.cancel()
                await attempt.task?.value
                let wakeID = attempt.wakeID
                let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wakeID)
                let initialClaim = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: session, dispatchID: dispatchID))
                XCTAssertNil(initialClaim.routineQuietMode, "Pre-renewal idle claim must not synthesize quiet mode before warm route rebinds")
                XCTAssertNotNil(runtime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: wakeID, endpoint: observerEndpoint))

                // Warm Turn 2 starts and renews the deferred lease on the exact same Antigravity socket — NO Turn 2 tools/list yet.
                let turn2Owner = session.beginRunAttempt(source: "warm antigravity turn 2 routine wake")
                session.runState = .running
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: runID, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )
                let acquired = await lease.acquire()
                XCTAssertTrue(acquired)

                // Warm renewal must restore deferred self_noop BEFORE any Turn 2 tools/list arrives.
                XCTAssertTrue(runtime.selfNoopHintIsCurrent(for: session))
                let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: initialClaim)
                XCTAssertEqual(proof.claim?.routineQuietMode, .selfNoopTool)
                XCTAssertNotNil(proof.quietOffer)
                XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatchID))
                let released = runtime.agentSessionLinkHandoffProviderInput(
                    for: session, dispatchID: dispatchID, claim: initialClaim, proof: proof
                )
                XCTAssertEqual(released.routineQuietMode, .selfNoopTool)
                let renderedPrompt = try XCTUnwrap(released.claim?.fragment)
                XCTAssertTrue(
                    renderedPrompt.contains("This replaces earlier routine wake instructions. If no action or reply is needed, call self_noop once and end without text."),
                    "Warm Turn 2 routine wake must receive exact Antigravity self_noop cue without waiting for Turn 2 tools/list"
                )

                // Execute a real self_noop-only Turn 2 through the ACP runner and verify quiet seal.
                let harness = AgentSessionLinkRunnerHarness(
                    headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }
                )
                let runner = ACPIntegratedAgentModeRunner(
                    hooks: harness.hooks,
                    terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
                    toolTrackingHooks: .noOp,
                    antigravityHostIsDrained: { _ in true }
                )
                let placement = session.reserveHostMarkerPlacement()
                XCTAssertTrue(session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex),
                    placement: placement
                ))
                let output = ToolOutputFormatter.rawJSONString(AgentSelfNoopTool.acknowledgement)
                try await runner.testSettleQuietReplay(session: session, runID: runID, owner: turn2Owner, controller: controller) {
                    let callResponse = try await endpoint.client.request(
                        method: "tools/call",
                        params: ["name": MCPWindowToolName.selfNoop, "arguments": [:]],
                        timeoutSeconds: 5
                    )
                    let callObject = try MCPExportWatchdogIntegrationTests.responseObject(from: callResponse)
                    let callResult = try XCTUnwrap(callObject["result"] as? [String: Any])
                    XCTAssertNotEqual(callResult["isError"] as? Bool, true)
                    XCTAssertNotNil(session.quietLedger.acceptedDeclarationInvocationID(owner: turn2Owner))
                    let start: [String: Any] = [
                        "sessionUpdate": "tool_call", "toolCallId": "warm-noop-1",
                        "name": "mcp_RepoPromptCE_self_noop", "status": "pending", "rawInput": [:]
                    ]
                    let progress: [String: Any] = [
                        "sessionUpdate": "tool_call_update", "toolCallId": "warm-noop-1", "status": "in_progress"
                    ]
                    let done: [String: Any] = [
                        "sessionUpdate": "tool_call_update", "toolCallId": "warm-noop-1", "status": "completed", "rawOutput": output
                    ]
                    let events = await controller.test_replayQuietNotifications(
                        [start, progress, done].map { ("session/update", ["sessionId": "warm", "update": $0]) },
                        sessionID: "warm", loadReplay: false
                    )
                    for case let .stream(result) in events {
                        session.noteAcceptedStream(result, owner: turn2Owner)
                        if let tool = AgentToolStreamEvent.from(result) {
                            XCTAssertTrue(runner.handleToolStreamEvent(tool, session: session))
                        }
                    }
                    var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: "end_turn")
                    stop.antigravityQuietEvidence = .idleStartEndTurn
                    session.noteAcceptedStream(stop, owner: turn2Owner)
                }
                XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 2, ordinaryThrough: 1))
                let wakeRows = session.items.filter { $0.sequenceIndex >= placement.sequenceIndex }
                XCTAssertEqual(wakeRows.first?.id, wakeID)
                XCTAssertTrue(wakeRows.allSatisfy { $0.quietCheckInWakeID == wakeID })
                await lease.cancelAndCleanup()
            }
        }

        func testDeferredSelfNoopUpgradeToCompleteListPreservesProofAndKillsSharedFenceOnAbsentList() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                let runID = try XCTUnwrap(session.runID)
                let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "upgrade turn 1 complete"))
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                _ = session.beginRunAttempt(source: "upgrade turn 2")
                session.runState = .running
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: runID, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )
                let acquired = await lease.acquire()
                XCTAssertTrue(acquired)
                let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                let route = try XCTUnwrap(resolvedRoute)
                let resolvedDeferred = await manager.debugRunCatalogProjection(for: runID)
                let deferredProjection = try XCTUnwrap(resolvedDeferred)
                XCTAssertNil(deferredProjection.hasAgentSessionLink)
                XCTAssertEqual(deferredProjection.selfNoopFence?.live(at: Date()), true)

                // A fresh positive Turn 2 tools/list arrives on the exact same route while qualification holds deferredProjection.
                _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                let resolvedComplete = await manager.debugRunCatalogProjection(for: runID)
                let completeProjection = try XCTUnwrap(resolvedComplete)
                XCTAssertGreaterThan(completeProjection.projectionRevision, deferredProjection.projectionRevision)
                XCTAssertEqual(completeProjection.upgradedFromDeferredRevision, deferredProjection.projectionRevision)
                XCTAssertEqual(completeProjection.hasAgentSessionLink, true)
                XCTAssertEqual(deferredProjection.selfNoopFence?.live(at: Date()), true, "Positive same-route upgrade shares live fence")
                let validFromDeferredRevision = await manager.hasCurrentReturnedTool(
                    definition, routeToken: route, projectionRevision: deferredProjection.projectionRevision
                )
                XCTAssertTrue(validFromDeferredRevision, "Qualification referencing deferred revision must stay valid across positive same-route upgrade")

                // A subsequent tools/list omitting self_noop must synchronously kill the shared fence and fail both revisions closed.
                await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in
                    tools.filter { $0.name != MCPWindowToolName.selfNoop }
                }
                defer {
                    Task { await manager.debugSetReturnedCatalogToolsForTesting(nil) }
                }
                _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                XCTAssertEqual(deferredProjection.selfNoopFence?.live(at: Date()), false)
                XCTAssertEqual(completeProjection.selfNoopFence?.live(at: Date()), false)
                let deferredAfterAbsent = await manager.hasCurrentReturnedTool(
                    definition, routeToken: route, projectionRevision: deferredProjection.projectionRevision
                )
                let completeAfterAbsent = await manager.hasCurrentReturnedTool(
                    definition, routeToken: route, projectionRevision: completeProjection.projectionRevision
                )
                XCTAssertFalse(deferredAfterAbsent)
                XCTAssertFalse(completeAfterAbsent)
                await lease.cancelAndCleanup()
            }
        }

        func testWarmAntigravityDeferredSelfNoopFailsClosedOnReplacementDisconnectRevocationAbsentListAndOwnInvalidation() async throws {
            for variant in ["process-replacement", "socket-disconnect", "outbound-revoked", "turn1-absent-self-noop", "own-session-invalidation", "global-self-noop-aba"] {
                try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, initialRoute in
                    let runID = try XCTUnwrap(session.runID)
                    let runtime = try XCTUnwrap(host.scope.linkExecution)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition

                    if variant == "turn1-absent-self-noop" {
                        await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in
                            tools.filter { $0.name != MCPWindowToolName.selfNoop }
                        }
                        _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                        await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    }

                    session.runState = .completed
                    XCTAssertTrue(session.endCurrentRunAttempt(source: "negative warm \(variant) turn 1"))
                    await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                    switch variant {
                    case "socket-disconnect":
                        endpoint.client.close()
                        await endpoint.connectionManager.stop()
                        await manager.debugRemoveConnection(endpoint.connectionID)
                    case "outbound-revoked":
                        await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [], outbound: [])
                    case "own-session-invalidation":
                        ServerNetworkManager.catalogAdvertisementDidChange(forSessionID: initialRoute.observerEndpoint.sessionID)
                    case "global-self-noop-aba":
                        ToolAvailabilityStore.shared.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.selfNoop)
                    default:
                        break
                    }

                    _ = session.beginRunAttempt(source: "negative warm \(variant) turn 2")
                    session.runState = .running
                    let registrationPID = variant == "process-replacement" ? getpid() + 99999 : getpid()
                    let lease = MCPBootstrapLease(
                        spec: .init(
                            runID: runID, gateID: UUID(), windowID: host.routeID,
                            tabID: session.tabID, clientName: endpoint.clientName,
                            restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                            purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        ),
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                        processRegistrationProvider: { .init(receipt: initialReceipt, pid: registrationPID) }
                    )
                    let acquired = await lease.acquire()
                    if variant == "process-replacement" || variant == "socket-disconnect" {
                        // Without a matching live deferred transport, policy stays pending (or fails) with no restored self_noop.
                        XCTAssertFalse(runtime.selfNoopHintIsCurrent(for: session), variant)
                        let projection = await manager.debugRunCatalogProjection(for: runID)
                        XCTAssertNil(projection?.returnedSelfNoop, variant)
                    } else {
                        XCTAssertTrue(acquired, variant)
                        XCTAssertFalse(runtime.selfNoopHintIsCurrent(for: session), variant)
                        let projection = await manager.debugRunCatalogProjection(for: runID)
                        XCTAssertNil(projection?.returnedSelfNoop, "Deferred self_noop must fail closed for \(variant)")
                        if let projection, let route = projection.routeToken {
                            let valid = await manager.hasCurrentReturnedTool(
                                definition, routeToken: route, projectionRevision: projection.projectionRevision
                            )
                            XCTAssertFalse(valid, variant)
                        }
                    }
                    await lease.cancelAndCleanup()
                }
            }
        }

        func testDeferredSelfNoopUpgradeRejectsPredecessorAfterOwnSessionBumpOrGlobalSelfNoopABA() async throws {
            for variant in ["own-session-clock-bump", "global-self-noop-aba"] {
                try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                    let runID = try XCTUnwrap(session.runID)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    session.runState = .completed
                    XCTAssertTrue(session.endCurrentRunAttempt(source: "aba \(variant) turn 1 complete"))
                    await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                    _ = session.beginRunAttempt(source: "aba \(variant) turn 2")
                    session.runState = .running
                    let lease = MCPBootstrapLease(
                        spec: .init(
                            runID: runID, gateID: UUID(), windowID: host.routeID,
                            tabID: session.tabID, clientName: endpoint.clientName,
                            restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                            purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                            requiresExpectedAgentPID: true
                        ),
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                        processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                    )
                    let acquired = await lease.acquire()
                    XCTAssertTrue(acquired, variant)
                    let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let route = try XCTUnwrap(resolvedRoute)
                    let resolvedDeferred = await manager.debugRunCatalogProjection(for: runID)
                    let deferredProjection = try XCTUnwrap(resolvedDeferred)
                    XCTAssertEqual(deferredProjection.selfNoopFence?.live(at: Date()), true, variant)
                    let validBeforeABA = await manager.hasCurrentReturnedTool(
                        definition, routeToken: route, projectionRevision: deferredProjection.projectionRevision
                    )
                    XCTAssertTrue(validBeforeABA, variant)

                    // Invalidate predecessor D without publishing a new observation, then land a fresh positive tools/list C.
                    switch variant {
                    case "own-session-clock-bump":
                        ServerNetworkManager.catalogAdvertisementDidChange(forSessionID: route.observerEndpoint.sessionID)
                    case "global-self-noop-aba":
                        ToolAvailabilityStore.shared.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.selfNoop)
                    default:
                        XCTFail("Unexpected variant \(variant)")
                    }
                    XCTAssertFalse(deferredProjection.hasUnchangedOffer, variant)

                    _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    let resolvedComplete = await manager.debugRunCatalogProjection(for: runID)
                    let completeProjection = try XCTUnwrap(resolvedComplete)
                    XCTAssertGreaterThan(completeProjection.projectionRevision, deferredProjection.projectionRevision, variant)
                    XCTAssertNil(
                        completeProjection.upgradedFromDeferredRevision,
                        "Invalidated deferred predecessor must never alias to a fresh complete list (\(variant))"
                    )
                    XCTAssertEqual(
                        deferredProjection.selfNoopFence?.live(at: Date()), false,
                        "Invalidated deferred predecessor fence must be killed on replacement (\(variant))"
                    )
                    XCTAssertEqual(completeProjection.selfNoopFence?.live(at: Date()), true, variant)
                    let deferredAfterABA = await manager.hasCurrentReturnedTool(
                        definition, routeToken: route, projectionRevision: deferredProjection.projectionRevision
                    )
                    let completeAfterABA = await manager.hasCurrentReturnedTool(
                        definition, routeToken: route, projectionRevision: completeProjection.projectionRevision
                    )
                    XCTAssertFalse(deferredAfterABA, "Invalidated deferred revision must stay rejected after fresh C (\(variant))")
                    XCTAssertTrue(completeAfterABA, "Fresh complete list C itself must remain valid (\(variant))")
                    await lease.cancelAndCleanup()
                }
            }
        }

        func testLastLinkRevocationAndTargetDeletionBetweenGrantReadAndRevalidationFailClosed() async throws {
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
            for variant in ["direct-last-link-revocation", "last-target-session-deletion"] {
                for phase in ["restore-deferred", "has-current-returned-tool"] {
                    try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, initialRoute in
                        let runID = try XCTUnwrap(session.runID)
                        let runtime = try XCTUnwrap(host.scope.linkExecution)
                        let observerEndpoint = initialRoute.observerEndpoint
                        let targetSessionID = UUID()
                        let targetEndpoint = DomainAgentSessionLinkEndpointIdentity(
                            windowID: observerEndpoint.windowID, workspaceID: observerEndpoint.workspaceID,
                            tabID: UUID(), sessionID: targetSessionID,
                            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 0
                        )
                        // Switch off debug endpoint overrides so the real authority owns outboundRevision and grants.
                        await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: nil, outbound: nil)
                        guard case let .reserved(reservation, _) = await authority.reserveLink(
                            observer: observerEndpoint, target: targetEndpoint
                        ) else {
                            XCTFail("Could not reserve live authority link for \(variant)/\(phase)")
                            return
                        }
                        let initialSnapshot = DomainAgentSessionObservationSnapshot(
                            sessionID: targetSessionID, displayName: "Last Worker", providerDisplayName: "Codex",
                            status: .running, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                            latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1)
                        )
                        _ = await authority.activateLink(
                            reservation: reservation, initialSnapshot: initialSnapshot, sourcePublicationSequence: 0
                        )
                        defer {
                            Task {
                                await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(nil)
                                _ = await authority.revoke(
                                    linkID: reservation.linkID, generation: reservation.generation, reason: .userRequested
                                )
                            }
                        }

                        // Refresh Turn 1 completeList under the real authority grant before completing Turn 1.
                        _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                        session.runState = .completed
                        XCTAssertTrue(session.endCurrentRunAttempt(source: "p1-2 \(variant)/\(phase) turn 1"))
                        await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                        var hookTriggered = false
                        let revokeLastLink: @Sendable () async -> Void = {
                            await MainActor.run { hookTriggered = true }
                            switch variant {
                            case "direct-last-link-revocation":
                                _ = await authority.revoke(
                                    linkID: reservation.linkID, generation: reservation.generation, reason: .userRequested
                                )
                            case "last-target-session-deletion":
                                // Simulate committed target deletion revoking the overseer's last link before async relist.
                                if let token = try? await MainActor.run(body: {
                                    try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: targetSessionID)
                                }) {
                                    await AgentSessionDeletionRegistry.shared.didCommitDurableDeletion(token)
                                }
                                _ = await authority.invalidateSession(sessionID: targetSessionID, reason: .sessionDeleted)
                            default:
                                break
                            }
                        }

                        _ = session.beginRunAttempt(source: "p1-2 \(variant)/\(phase) turn 2")
                        session.runState = .running
                        if phase == "restore-deferred" {
                            await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(revokeLastLink)
                        }
                        let lease = MCPBootstrapLease(
                            spec: .init(
                                runID: runID, gateID: UUID(), windowID: host.routeID,
                                tabID: session.tabID, clientName: endpoint.clientName,
                                restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                                purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                                requiresExpectedAgentPID: true
                            ),
                            routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                            processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                        )
                        let acquired = await lease.acquire()
                        XCTAssertTrue(acquired, "\(variant)/\(phase)")

                        if phase == "restore-deferred" {
                            await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(nil)
                            XCTAssertTrue(hookTriggered, "Expected grant-read interleaving hook to fire for \(variant)/\(phase)")
                            XCTAssertFalse(runtime.selfNoopHintIsCurrent(for: session), "\(variant)/\(phase)")
                            let projection = await manager.debugRunCatalogProjection(for: runID)
                            XCTAssertNil(
                                projection?.returnedSelfNoop,
                                "Last-link revocation after grant read must fail closed during restoreDeferredSelfNoop (\(variant))"
                            )
                        } else {
                            let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                            let route = try XCTUnwrap(resolvedRoute)
                            let resolvedDeferred = await manager.debugRunCatalogProjection(for: runID)
                            let deferred = try XCTUnwrap(resolvedDeferred)
                            XCTAssertNotNil(deferred.returnedSelfNoop, "\(variant)/\(phase)")

                            await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(revokeLastLink)
                            let valid = await manager.hasCurrentReturnedTool(
                                definition, routeToken: route, projectionRevision: deferred.projectionRevision
                            )
                            await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(nil)
                            XCTAssertTrue(hookTriggered, "Expected grant-read interleaving hook to fire for \(variant)/\(phase)")
                            XCTAssertFalse(
                                valid,
                                "Last-link revocation after grant read must fail closed during hasCurrentReturnedTool (\(variant))"
                            )
                        }
                        await lease.cancelAndCleanup()
                    }
                }
            }
        }

        func testConcurrentUnrelatedChurnDuringSelfNoopSamplingAwaitsStillSucceedsWhileOwnBumpFailsClosed() async throws {
            let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                let runID = try XCTUnwrap(session.runID)
                let runtime = try XCTUnwrap(host.scope.linkExecution)
                session.runState = .completed
                XCTAssertTrue(session.endCurrentRunAttempt(source: "p2 churn turn 1"))
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                var betweenSamplesHits = 0
                var grantRevalidationHits = 0
                var afterGrantReadHits = 0
                let bumpUnrelated: @Sendable () async -> Void = {
                    await MainActor.run {
                        AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: UUID())
                        AgentRuntimeCatalogAdvertisementSignal.didChange(sessionID: UUID())
                        ServerNetworkManager.catalogAdvertisementDidChange(forSessionIDs: [UUID()])
                        AgentSessionLinkCandidateReadinessSignal.didChange(sessionID: nil)
                    }
                }
                await manager.debugSetBetweenRunCatalogOfferInputSamplesForTesting {
                    await MainActor.run { betweenSamplesHits += 1 }
                    await bumpUnrelated()
                }
                await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting {
                    await MainActor.run { grantRevalidationHits += 1 }
                    await bumpUnrelated()
                }
                await manager.debugSetAfterLiveSelfNoopGrantReadForTesting {
                    await MainActor.run { afterGrantReadHits += 1 }
                    await bumpUnrelated()
                }
                defer {
                    Task {
                        await manager.debugSetBetweenRunCatalogOfferInputSamplesForTesting(nil)
                        await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting(nil)
                        await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(nil)
                    }
                }

                let globalBefore = ServerNetworkManager.catalogAdvertisementRevision
                _ = session.beginRunAttempt(source: "p2 churn turn 2")
                session.runState = .running
                let lease = MCPBootstrapLease(
                    spec: .init(
                        runID: runID, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )
                let acquired = await lease.acquire()
                XCTAssertTrue(acquired)
                XCTAssertGreaterThan(betweenSamplesHits, 0)
                XCTAssertGreaterThan(grantRevalidationHits, 0)
                XCTAssertGreaterThan(afterGrantReadHits, 0)
                XCTAssertGreaterThan(ServerNetworkManager.catalogAdvertisementRevision, globalBefore)
                XCTAssertTrue(runtime.selfNoopHintIsCurrent(for: session), "Unrelated churn during awaits must not drop deferred self_noop")

                let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                let route = try XCTUnwrap(resolvedRoute)
                let resolvedDeferred = await manager.debugRunCatalogProjection(for: runID)
                let deferred = try XCTUnwrap(resolvedDeferred)
                XCTAssertNotNil(deferred.returnedSelfNoop)

                let globalBeforeProof = ServerNetworkManager.catalogAdvertisementRevision
                let validUnderUnrelatedChurn = await manager.hasCurrentReturnedTool(
                    definition, routeToken: route, projectionRevision: deferred.projectionRevision
                )
                XCTAssertGreaterThan(ServerNetworkManager.catalogAdvertisementRevision, globalBeforeProof)
                XCTAssertTrue(validUnderUnrelatedChurn, "Unrelated churn during self_noop proof awaits must still succeed")

                // General (non-self_noop) catalog sampling must keep its strict global advertisement clock guard.
                let generalInputs = await manager.runCatalogOfferInputs(route: route)
                XCTAssertNil(generalInputs, "General offer-input sampling must still fail closed on global clock churn")
                let generalGrantSnapshot = await manager.liveSessionLinkGrantSnapshot(connectionID: endpoint.connectionID)
                XCTAssertNil(generalGrantSnapshot, "General grant snapshot must still fail closed on global clock churn")

                // Own-session bump during self_noop sampling await must fail closed.
                await manager.debugSetBetweenRunCatalogOfferInputSamplesForTesting(nil)
                await manager.debugSetAfterLiveSelfNoopGrantReadForTesting(nil)
                await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting {
                    ServerNetworkManager.catalogAdvertisementDidChange(forSessionID: route.observerEndpoint.sessionID)
                }
                let validUnderOwnBump = await manager.hasCurrentReturnedTool(
                    definition, routeToken: route, projectionRevision: deferred.projectionRevision
                )
                XCTAssertFalse(validUnderOwnBump, "Own-session clock bump during self_noop await must fail closed")

                await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting(nil)
                await lease.cancelAndCleanup()
            }
        }
    }
#endif
