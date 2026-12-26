import Combine
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@AgentSessionActor
enum AgentSessionHostDrainTestEffects {
    static var empty: AgentSessionHostDrainRuntime.EffectJoin {
        .init(hasPending: { _ in false }, drain: { _ in }, hasPendingInScope: { false }, drainScope: {})
    }
}

@AgentSessionActor
final class AgentSessionRuntimeStoreTests: XCTestCase {
    func testDrainRetainsHostThroughNonterminalEffectAndAcknowledgesDeallocation() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let gate = AgentSessionLinkStopSignal<Bool>()
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let effect = interactions.performEffect(for: session) { _ = await gate.value() }
        let releaseEntered = AgentSessionLinkStopSignal<Bool>()
        let releaseGate = AgentSessionLinkStopSignal<Bool>()
        var resourceReleases = 0
        var owner: NSObject? = NSObject()
        weak var weakOwner: NSObject?
        weakOwner = owner
        let drain = try AgentSessionHostDrainRuntime.begin(scope: scope, owner: XCTUnwrap(owner), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { [owner] _ in withExtendedLifetime(owner) {} }, probe: { _, current in current() }
        ), releaseResources: {
            XCTAssertTrue(scope.hasReleasedWriterClaims, "Resource release follows the full exact drain acknowledgement")
            resourceReleases += 1
            releaseEntered.finish(true)
            _ = await releaseGate.value()
        })
        owner = nil
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertNotNil(weakOwner)
        XCTAssertEqual(store.retainedDrains.count, 1)
        XCTAssertTrue(scope.isRetiring)
        gate.finish(true)
        await effect.value
        _ = await releaseEntered.value()
        let cancelledWaiter = Task { await drain.wait(until: .now.advanced(by: .seconds(5))) }
        cancelledWaiter.cancel()
        let cancelled = await cancelledWaiter.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertNil(drain.outcome)
        XCTAssertNotNil(weakOwner, "Completed session effects do not skip the original resource-release producer")
        XCTAssertEqual(store.retainedDrains.count, 1)
        releaseGate.finish(true)
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(scope.hasReleasedWriterClaims)
        XCTAssertEqual(resourceReleases, 1)
        XCTAssertTrue(store.retainedDrains.isEmpty)
        XCTAssertNil(weakOwner)
    }

    func testHostReleaseJoinsScopeInteractionCleanupForPreviouslyRemovedObject() async {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let gate = AgentSessionLinkStopSignal<Void>()
        interactions.performEffect(for: session) { await gate.value() }
        scope.replaceSessions([:])
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: NSObject(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain())
        XCTAssertEqual(store.retainedDrains.count, 1)
        gate.finish(())
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(store.retainedDrains.isEmpty)
    }

    func testHostAggregateJoinsRemovedContinuationWorktreeAndStorageAccess() async {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let entered = expectation(description: "originating continuation entered")
        let gate = AgentSessionLinkStopSignal<Void>()
        scope.continuation.test_beforeScheduledACPFollowUpStart = {
            entered.fulfill()
            await gate.value()
        }
        scope.continuation.scheduleTypedACPFollowUp(session: session, instruction: .providerOnly("unstarted"), launch: nil)
        await fulfillment(of: [entered], timeout: 5)
        scope.worktrees.beginPendingOperation()
        let saveID = UUID()
        XCTAssertTrue(scope.saveQueue.begin(sessionID: saveID))
        scope.replaceSessions([:])
        let drain = AgentSessionHostDrainRuntime.begin(scope: scope, owner: NSObject(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in XCTFail("No current participant") }, probe: { _, _ in false }
        ))
        drain.attemptRecovery()
        let before = await drain.wait(until: .now)
        XCTAssertEqual(before, .timedOut)
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain())
        gate.finish(())
        await scope.continuation.drainPendingStarts(for: session)
        scope.worktrees.endPendingOperation()
        XCTAssertFalse(scope.releaseWriterClaimsAfterHostDrain(), "Storage access still belongs to its original owner")
        XCTAssertFalse(scope.saveQueue.finish(sessionID: saveID))
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(store.retainedDrains.isEmpty)
        XCTAssertEqual(session.runState, .idle, "Joining a removed continuation must not launch a new run")
    }

    func testSettlementObservationBuffersCompletionBeforeWaitAndWorktreeIsScopeWide() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let (id, changes) = scope.observeSettlement()
        defer { scope.removeSettlementObserver(id) }
        scope.worktrees.beginPendingOperation()
        scope.beginRetirement()
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.worktree))
        XCTAssertFalse(scope.releaseWriterClaim(for: session))
        scope.worktrees.endPendingOperation()
        var iterator = changes.makeAsyncIterator()
        let completion: Void? = await iterator.next()
        XCTAssertNotNil(completion)
        XCTAssertTrue(scope.releaseWriterClaim(for: session))
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
    }

    func testPerSessionReleaseWaitsForItsInteractionEffectNotASibling() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let held = scope.makeSession(tabID: UUID()), sibling = scope.makeSession(tabID: UUID())
        scope.replaceSessions([held.tabID: held, sibling.tabID: sibling])
        let interactions = scope.interactions(routeID: -1406, approvalStore: ApplyEditsApprovalStore())
        let entered = expectation(description: "interaction effect entered")
        var release: CheckedContinuation<Void, Never>?
        interactions.test_beforeApprovalCancellation = {
            await withCheckedContinuation { release = $0
                entered.fulfill()
            }
        }
        interactions.cancelPendingApplyEditsReview(for: held, reason: "fixture retirement")
        await fulfillment(of: [entered], timeout: 2)
        scope.beginRetirement()
        held.isDirty = false
        sibling.isDirty = false
        XCTAssertTrue(scope.settlement(for: held).blockers.contains(.effects))
        XCTAssertFalse(scope.releaseWriterClaim(for: held))
        XCTAssertTrue(scope.releaseWriterClaim(for: sibling))
        release?.resume()
        await interactions.drainPendingEffects(for: held)
        XCTAssertTrue(scope.releaseWriterClaim(for: held))
    }

    /// M9.4 phase 0 pins today's cancelling policy; later detach phases must flip this deliberately.
    func testLegacyWindowCloseCancelsOwnedRunBeforeDetachingPresentation() async {
        let (vm, session, ownership) = await makeLegacyRunningFixture()
        let local = AgentQueuedComposerTurn(displayText: "later", tags: [], workflow: nil, workflowGeneration: 0)
        session.pendingInstructions = [
            .providerOnly("private"),
            .init(providerText: "expanded", localDraftText: "later", stopFence: .init(session: session), queuedTurn: local)
        ]
        await vm.prepareForWindowClose()
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session), [.init(text: "later", tags: [], workflow: nil)])
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
        let activeTabsEmpty = await MainActor.run { vm.tabsWithActiveAgentRun.isEmpty }
        XCTAssertTrue(activeTabsEmpty)
        await vm.test_retireAndCancelFixture()
    }

    func testLegacyWorkspaceSwitchCancelsOwnedRunWithoutRetiringWriter() async throws {
        let (vm, session, ownership) = await makeLegacyRunningFixture()
        let identity = try controlWriterIdentity(for: session)
        let provider = await MainActor.run {
            AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: vm)
        }
        let initialCount = await MainActor.run { provider.switchSessionItems().first?.count }
        XCTAssertEqual(initialCount, 1)
        await provider.cancelSwitchSessions()
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
        let itemsEmpty = await MainActor.run { provider.switchSessionItems().isEmpty }
        XCTAssertTrue(itemsEmpty)
        XCTAssertEqual(try controlWriterIdentity(for: session), identity, "A workspace switch cancels but does not elect a writer")
        await vm.test_retireAndCancelFixture()
    }

    private func makeLegacyRunningFixture() async -> (AgentModeViewModel, AgentTabSession, AgentRunOwnership) {
        let vm = await MainActor.run {
            AgentModeViewModel(
                testWindowID: -1406,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Characterisation must not launch a provider") }
            )
        }
        await vm.test_ensureRuntimeBootstrapped()
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .openCode
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        await vm.test_installLiveSession(session)
        let ownership = session.beginRunAttempt(source: "m9.4.legacy-presentation-policy")
        session.runState = .running
        vm.test_runtimeScope.presentation.makeRunHooks().setAgentRunActive(session, true)
        return (vm, session, ownership)
    }

    func testViewModelPublishesBeforeStorageChangesAndUsesRuntimeIndex() async {
        let vm = await MainActor.run {
            AgentModeViewModel(
                testWindowID: -1406,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Store publication must not launch a provider") }
            )
        }
        await vm.test_ensureRuntimeBootstrapped()
        XCTAssertTrue(vm.test_runtimeScope === vm.test_runtimeHost.scope)
        XCTAssertTrue(vm.test_runtimeScope.executableHost === vm.test_runtimeHost, "An existing writer scope must resolve its original executable composition")
        let codexCoordinator = vm.test_runtimeHost.codexCoordinator
        let claudeCoordinator = vm.test_runtimeHost.claudeCoordinator
        let coordinatorsMatch = await MainActor.run {
            vm.codexCoordinator === codexCoordinator && vm.claudeCoordinator === claudeCoordinator
        }
        XCTAssertTrue(coordinatorsMatch)
        XCTAssertNotNil(vm.test_runtimeHost.scope.execution, "Compose execution before creating a visible session")
        XCTAssertNotNil(vm.test_runtimeHost.scope.linkExecution)
        XCTAssertTrue(vm.test_runtimeHost.scope.sessions.isEmpty)
        let session = vm.test_runtimeHost.scope.makeSession(tabID: UUID())
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID))
        let tabID = session.tabID
        let willChangeBox = await MainActor.run { () -> (observed: Box<[Bool]>, subscription: AnyCancellable) in
            let observed = Box<[Bool]>([])
            let subscription = vm.objectWillChange.sink {
                observed.value.append(vm.sessions[tabID] != nil)
            }
            return (observed, subscription)
        }
        defer {
            let subscription = willChangeBox.subscription
            Task { @MainActor in subscription.cancel() }
        }
        await vm.test_installLiveSession(session)
        let firstInstallObserved = await MainActor.run { willChangeBox.observed.value.first }
        XCTAssertEqual(firstInstallObserved, false, "Preserve @Published will-change ordering.")
        let installedOnVM = await MainActor.run { vm.sessions[tabID] === session }
        XCTAssertTrue(installedOnVM)
        XCTAssertEqual(vm.test_runtimeScope.liveSessionTabIDs(for: sessionID), [tabID])
        await MainActor.run { willChangeBox.observed.value.removeAll() }
        await MainActor.run { vm.test_removeSession(tabID: tabID) }
        let firstRemoveObserved = await MainActor.run { willChangeBox.observed.value.first }
        XCTAssertEqual(firstRemoveObserved, true)
        let removedOnVM = await MainActor.run { vm.sessions[tabID] == nil }
        XCTAssertTrue(removedOnVM)
        try? await AsyncTestWait.waitUntil("runtime index clears removed session") {
            await AgentSessionActor.run {
                vm.test_runtimeScope.liveSessionTabIDs(for: sessionID).isEmpty && session.persistentSessionBindingDidChange == nil
            }
        }
        XCTAssertTrue(vm.test_runtimeScope.liveSessionTabIDs(for: sessionID).isEmpty)
        XCTAssertNil(session.persistentSessionBindingDidChange)
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) {
            self.value = value
        }
    }
}

@AgentSessionActor
final class AgentSessionAdministrationRuntimeTests: XCTestCase {
    func testForkRejectsReacquiredSourceBeforeDestinationPreparation() async throws {
        let fixture = try Fixture()
        var preparations = 0
        fixture.scope.administration.prepareForkDestination = { _ in
            preparations += 1
            throw SessionAdminHostError.sessionUnavailable
        }
        fixture.scope.replaceSessions([:])
        fixture.scope.replaceSessions([fixture.source.tabID: fixture.source])
        XCTAssertFalse(fixture.command.isCurrent)
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("An old incarnation cannot start a fork")
        } catch {}
        XCTAssertEqual(preparations, 0)
    }

    func testForkPreparationCarriesExactIncarnationAcrossSuspension() async throws {
        let fixture = try Fixture()
        fixture.scope.administration.prepareForkDestination = { request in
            XCTAssertTrue(request.source === fixture.source)
            XCTAssertEqual(request.workspaceID, fixture.command.identity.workspaceID)
            XCTAssertTrue(request.isStillAuthorized())
            await Task.yield()
            fixture.scope.replaceSessions([:])
            fixture.scope.replaceSessions([fixture.source.tabID: fixture.source])
            XCTAssertFalse(request.isStillAuthorized(), "Same object and session ID cannot reacquire the old command")
            throw SessionAdminHostError.authorityEnded
        }
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("Preparation must not commit after losing its source")
        } catch {}
        XCTAssertEqual(fixture.scope.sessions.count, 1)
    }

    func testCommittedDestinationReceiptSurvivesLateSourceRevocation() async throws {
        let fixture = try Fixture()
        var authorized = true
        let destination = fixture.scope.makeSession(tabID: UUID())
        let destinationID = UUID()
        destination.installPersistentSessionBinding(.init(
            tabID: destination.tabID, sessionID: destinationID, workspaceID: fixture.command.identity.workspaceID
        ))
        destination.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.scope.administration.prepareForkDestination = { request in
            XCTAssertTrue(request.isStillAuthorized())
            fixture.scope.replaceSessions([fixture.source.tabID: fixture.source, destination.tabID: destination])
            guard case let .unique(destinationWriter) = fixture.store.resolveWriter(sessionID: destinationID) else {
                throw SessionAdminHostError.sessionUnavailable
            }
            let receipt = AgentSessionAdministrationRuntime.ForkReceipt(identity: destinationWriter.identity)
            await Task.yield()
            authorized = false
            XCTAssertFalse(request.isStillAuthorized())
            // A later occupant of the same tab must never replace the acknowledged destination.
            destination.installPersistentSessionBinding(.init(
                tabID: destination.tabID, sessionID: UUID(), workspaceID: fixture.command.identity.workspaceID
            ))
            // Simulates the existing creation owner's durable receipt, not persistence itself.
            return receipt
        }
        let result = try await fixture.scope.administration.fork(
            command: fixture.command, upToItemID: UUID(), isStillAuthorized: { authorized }
        )
        XCTAssertEqual(result, destinationID)
        XCTAssertTrue(fixture.scope.sessions[destination.tabID] === destination)
        XCTAssertNotEqual(destination.activeAgentSessionID, result, "Completion must report the saved fork, not the replacement")
    }

    func testForeignDestinationReceiptReportsPartialIdentityWithoutRetargeting() async throws {
        let fixture = try Fixture(), foreign = try Fixture()
        fixture.scope.administration.prepareForkDestination = { _ in .init(identity: foreign.command.identity) }
        do {
            _ = try await fixture.scope.administration.fork(command: fixture.command, upToItemID: UUID(), isStillAuthorized: { true })
            XCTFail("A foreign destination cannot acknowledge this fork")
        } catch let partial as SessionAdminPartialForkError {
            XCTAssertEqual(partial.sessionID, foreign.command.identity.sessionID)
            XCTAssertEqual(partial.code, "target_changed")
        }
        XCTAssertEqual(fixture.scope.sessions.count, 1)
        XCTAssertEqual(foreign.scope.sessions.count, 1)
        XCTAssertTrue(foreign.command.isCurrent)
    }

    private struct Fixture {
        let store: AgentSessionRuntimeStore
        let scope: AgentSessionRuntimeStore.Scope
        let source: AgentTabSession
        let command: AgentSessionRuntimeStore.Command

        @AgentSessionActor
        init() throws {
            store = AgentSessionRuntimeStore()
            scope = store.makeScope()
            source = scope.makeSession(tabID: UUID())
            let workspaceID = UUID(), sessionID = UUID()
            source.installPersistentSessionBinding(.init(tabID: source.tabID, sessionID: sessionID, workspaceID: workspaceID))
            source.recordRestorationAuthoritative(.persistedPayloadApplied)
            scope.replaceSessions([source.tabID: source])
            guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID) else {
                throw SessionAdminHostError.sessionUnavailable
            }
            command = try writer.admitCommand().get()
        }
    }
}

@AgentSessionActor
final class AgentSessionRuntimePermissionPreferencesTests: XCTestCase {
    func testSecurePreferenceDowngradeRetiresRetainedAntigravityController() async throws {
        try await assertRetainedAntigravityControllerRetires { secureStore, _ in
            XCTAssertTrue(secureStore.setAntigravityPermissionLevel(.default))
        }
    }

    func testSafeDefaultsProfileRetiresRetainedAntigravityController() async throws {
        try await assertRetainedAntigravityControllerRetires { _, session in
            session.permissionProfile = .mcpSafeDefaults
        }
    }

    private func assertRetainedAntigravityControllerRetires(
        changePermission: (AgentPermissionSecureStore, AgentTabSession) -> Void
    ) async throws {
        let secureStore = AgentPermissionSecureStore(secureStrings: SecureKeysService(secureStorage: EphemeralSecureKeyValueStore()))
        XCTAssertTrue(secureStore.setAntigravityPermissionLevel(.yolo))
        let binding = AgentModeProviderBindingService(preferences: AgentProviderPreferenceSnapshotStore(securePermissions: secureStore))
        let host = await MainActor.run {
            let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
            let codex = CodexAgentModeCoordinator(
                windowID: route.identity.routeID, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
                codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("Permission updates must not start Codex") },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                shouldManageCodexTooling: false, codexHookApprovalSettings: GlobalSettingsStore.shared
            )
            return AgentSessionRuntimeHost(
                route: route, codexCoordinator: codex,
                claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in nil }),
                providerResources: .live(), runRoutingCleaner: { _, _, _ in }, runToolCanceller: { _, _ in 0 },
                providerBindingService: binding
            )
        }
        let session = host.scope.makeSession(tabID: UUID())
        session.selectedAgent = .antigravity
        let controller = try makeAntigravityController()
        session.acpController = controller
        host.scope.replaceSessions([session.tabID: session])
        host.scope.retainExecutableHost()
        addTeardownBlock { @AgentSessionActor in
            await controller.shutdown()
            host.scope.replaceSessions([:])
            let drain = host.beginRetirement(adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                captureProvider: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            ))
            drain.attemptRecovery()
            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(outcome, .released)
        }
        XCTAssertNil(host.scope.presentation.currentAttachment(for: session))
        let retired = expectation(description: "the original Antigravity controller closes its event stream")
        let events = await controller.currentEventsStream()
        let observeRetirement = Task {
            for await _ in events {}
            retired.fulfill()
        }
        defer { observeRetirement.cancel() }
        changePermission(secureStore, session)
        await fulfillment(of: [retired], timeout: 5)
    }

    func testViewModelReplacementDetachesOldObjectAndCloseDrainsBeforeDetach() async throws {
        var vm: AgentModeViewModel? = await MainActor.run {
            AgentModeViewModel(
                testWindowID: -1406,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Presentation attachment cannot launch providers") }
            )
        }
        await vm?.test_ensureRuntimeBootstrapped()
        let first = AgentTabSession(tabID: UUID())
        await vm?.test_installLiveSession(first)
        let hooks = try XCTUnwrap(vm?.test_runtimeScope.presentation.makeRunHooks())
        hooks.setAgentRunActive(first, true)
        try await AsyncTestWait.waitUntil("first active tab reflected on VM") { [vm] in
            await MainActor.run { vm?.tabsWithActiveAgentRun == [first.tabID] }
        }
        let replacement = AgentTabSession(tabID: first.tabID)
        await vm?.test_installLiveSession(replacement)
        hooks.setAgentRunActive(replacement, true)
        hooks.setAgentRunActive(first, false)
        try await AsyncTestWait.waitUntil("replacement active tab reflected on VM") { [vm] in
            await MainActor.run { vm?.tabsWithActiveAgentRun == [replacement.tabID] }
        }
        let currentVM = vm
        let activeTabs = await MainActor.run { currentVM?.tabsWithActiveAgentRun }
        XCTAssertEqual(activeTabs, [replacement.tabID], "Late predecessor settlement cannot clear a successor's activity")
        XCTAssertNotNil(replacement.activeAgentRunStartedAt)
        await vm?.prepareForWindowClose()
        vm = nil
        hooks.setAgentRunActive(replacement, false)
        XCTAssertNil(replacement.activeAgentRunStartedAt)
    }

    @MainActor
    func testCodexComputerUseIsVisibleBeforeSettingsPublishesEachToggle() async {
        let settings = GlobalSettingsStore.shared
        let original = settings.codexComputerUseEnabled()
        defer { settings.setCodexComputerUseEnabled(original) }
        var observed: [Bool] = []
        let viewModel = AgentProviderPermissionsSettingsViewModel(onProviderPreferenceChanged: { id in
            XCTAssertEqual(id, .codex)
            observed.append(CodexAgentModeBooleanPreference.computerUse.isEnabled(defaults: .standard))
        })
        viewModel.applyCodexToolSettingMutation(.computerUse(enabled: !original))
        viewModel.applyCodexToolSettingMutation(.computerUse(enabled: original))
        XCTAssertEqual(observed, [!original, original])
        XCTAssertEqual(settings.codexComputerUseEnabled(), original)

        let store = AgentProviderPreferenceSnapshotStore()
        await store.setCodexComputerUseEnabled(!original)
        let revision = await store.revision(for: .codex)
        XCTAssertEqual(revision, 1)
        XCTAssertEqual(CodexAgentModeBooleanPreference.computerUse.isEnabled(defaults: .standard), !original)
    }

    @MainActor
    func testCodexBooleanPreferencesAndReasoningSummariesReadFromAnyThreadSnapshot() async {
        let originalSummaries = GlobalSettingsStore.shared.codexReasoningSummariesEnabled()
        let originalApps = GlobalSettingsStore.shared.codexAppsEnabled()
        defer {
            GlobalSettingsStore.shared.setCodexReasoningSummariesEnabled(originalSummaries)
            GlobalSettingsStore.shared.setCodexAppsEnabled(originalApps)
        }

        GlobalSettingsStore.shared.setCodexReasoningSummariesEnabled(true)
        GlobalSettingsStore.shared.setCodexAppsEnabled(true)

        let offMain = await Task.detached { () -> (Bool, Bool, Bool) in
            (
                !Thread.isMainThread,
                CodexReasoningSummaries.isEnabled,
                CodexAgentModeBooleanPreference.apps.isEnabled(defaults: .standard)
            )
        }.value

        XCTAssertTrue(offMain.0)
        XCTAssertTrue(offMain.1)
        XCTAssertTrue(offMain.2)

        GlobalSettingsStore.shared.setCodexReasoningSummariesEnabled(false)
        GlobalSettingsStore.shared.setCodexAppsEnabled(false)

        let offMainAfterReset = await Task.detached { () -> (Bool, Bool) in
            (
                CodexReasoningSummaries.isEnabled,
                CodexAgentModeBooleanPreference.apps.isEnabled(defaults: .standard)
            )
        }.value

        XCTAssertFalse(offMainAfterReset.0)
        XCTAssertFalse(offMainAfterReset.1)
    }

    private func makeAntigravityController() throws -> ACPAgentSessionController {
        // Construct the launch configuration for the test and never start its process.
        let names = ACPToolNameResolution(
            isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil },
            isRepoPromptToolNameWithServerPrefix: { _ in false }
        )
        let provider = AntigravityACPAgentProvider(
            executablePath: "/usr/bin/true", harnessPath: nil, installedRuntime: { nil },
            prepareSessionHome: { FileManager.default.temporaryDirectory }, toolNames: names,
            installedCLI: { "/usr/bin/true" }, includeRepoPromptMCPServer: false
        )
        return try ACPAgentSessionController(
            provider: provider,
            runRequest: ACPRunRequest(
                agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil,
                attachments: [], taskLabelKind: nil, sessionModeID: "yolo", autoApproveAllToolPermissions: true
            ),
            host: ACPAgentSessionAppHost(allowsModelCatalogPublication: false)
        )
    }
}
