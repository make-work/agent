import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import XCTest

final class ClaudeNativeApprovalAndResumeTests: XCTestCase {
    private let ownServer = MCPIntegrationHelper.repoPromptMCPServerName

    enum ResolverError: Error {
        case unsupportedModel
    }

    actor RecordingLaunchEnvironmentResolver: ClaudeCodeLaunchEnvironmentResolving {
        private(set) var requestedModels: [String?] = []

        func resolve(
            variant _: ClaudeCodeRuntimeVariant,
            requestedModel: String?
        ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            requestedModels.append(requestedModel)
            guard requestedModel != "glm-5-turbo:xhigh" else {
                throw ResolverError.unsupportedModel
            }
            return ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: "sonnet",
                environmentOverrides: [:],
                backendID: .glmZAI
            )
        }
    }

    func testNativeFlagResolutionPassesEncodedGLMModelToResolver() async throws {
        let resolver = RecordingLaunchEnvironmentResolver()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(
                commandName: "/usr/bin/false",
                runtimeVariant: .glm
            ),
            environmentResolver: resolver
        )

        do {
            _ = try await controller.test_resolveApplyFlagSettingsRequest(model: "glm-5-turbo:xhigh")
            XCTFail("Expected encoded unsupported GLM XHigh model to be rejected by the resolver")
        } catch ResolverError.unsupportedModel {
            // Expected.
        }

        let requestedModels = await resolver.requestedModels
        XCTAssertEqual(requestedModels, ["glm-5-turbo:xhigh"])
    }

    func testNativeLiveModelSwitchRequiresRestartWhenLaunchEnvironmentChanges() async {
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(
                commandName: "/usr/bin/false",
                runtimeVariant: .glm
            )
        )
        let directGLM = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "sonnet",
            environmentOverrides: [
                "ANTHROPIC_DEFAULT_OPUS_MODEL": "glm-5-turbo",
                "ANTHROPIC_DEFAULT_SONNET_MODEL": "glm-5-turbo"
            ],
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )
        let slotGLM = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "sonnet",
            environmentOverrides: [
                "ANTHROPIC_DEFAULT_OPUS_MODEL": "glm-4.7",
                "ANTHROPIC_DEFAULT_SONNET_MODEL": "glm-4.7"
            ],
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )
        let sameEnvironmentDifferentFlagModel = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "opus",
            environmentOverrides: directGLM.environmentOverrides,
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )

        let directToSlotRequiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
            activeLaunchEnvironment: directGLM,
            nextLaunchEnvironment: slotGLM
        )
        let sameEnvironmentRequiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
            activeLaunchEnvironment: directGLM,
            nextLaunchEnvironment: sameEnvironmentDifferentFlagModel
        )

        XCTAssertTrue(directToSlotRequiresRestart)
        XCTAssertFalse(sameEnvironmentRequiresRestart)

        for backendID: ClaudeCompatiblePluginBackendID? in [nil, .kimi, .custom] {
            let otherBackend = ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: directGLM.effectiveModel,
                environmentOverrides: directGLM.environmentOverrides,
                backendID: backendID,
                suppressesEffortSettings: directGLM.suppressesEffortSettings
            )
            let requiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
                activeLaunchEnvironment: directGLM,
                nextLaunchEnvironment: otherBackend
            )
            XCTAssertTrue(requiresRestart, "Backend identity changes must require a restart")
        }
    }

    private actor ApplicationGate {
        private let fence = TestReleaseFence(name: "native configuration application")
        private var hold = true

        func waitUntilEntered() async throws {
            guard await fence.waitUntilEntered(timeout: 3) else {
                fence.release()
                throw CancellationError()
            }
        }

        func respond() async -> [String: Any] {
            if hold {
                hold = false
                await fence.enterAndWait()
            }
            return [:]
        }

        nonisolated func resume() {
            fence.release()
        }
    }

    fileprivate final class WrittenLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [Data] = []
        func append(_ line: Data) {
            lock.lock()
            defer { lock.unlock() }
            lines.append(line)
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return lines.count
        }

        func line(at index: Int) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return lines.indices.contains(index) ? lines[index] : nil
        }
    }

    private actor PassthroughResolver: ClaudeCodeLaunchEnvironmentResolving {
        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    private struct DeletableKeyResolver: ClaudeCodeLaunchEnvironmentResolving {
        let deletions = OSAllocatedUnfairLock(initialState: 0)

        func keyDeletions(for _: ClaudeCodeRuntimeVariant) -> Int {
            deletions.withLock { $0 }
        }

        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    func testProcessTakesNoInputAfterItsKeyIsDeleted() async throws {
        let resolver = DeletableKeyResolver()
        let controller = applicationController(resolver: resolver)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        guard case let .applied(proof) = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        else { return XCTFail("The key is still there") }

        resolver.deletions.withLock { $0 += 1 }
        do {
            _ = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
            XCTFail("The next turn must be refused")
        } catch let failure as NativeAgentRuntimeConfigurationFailure {
            // Not `liveModelSwitchRequiresRestart`: a new process could pair the new key with the old address.
            guard case NativeAgentRuntimeControllerError.launchKeyDeleted = failure.underlyingError else {
                return XCTFail("\(failure.underlyingError)")
            }
        }
        // A steer that was already prepared, and a compaction or command.
        do {
            _ = try await controller.sendUserMessage("steer", configuration: proof)
            XCTFail("The steer must be refused")
        } catch NativeAgentRuntimeControllerError.launchKeyDeleted {}
        do {
            _ = try await controller.sendUserMessage("/compact")
            XCTFail("The compaction must be refused")
        } catch NativeAgentRuntimeControllerError.launchKeyDeleted {}
        XCTAssertEqual(writes.count, 0)
    }

    private func applicationController(
        resolver: any ClaudeCodeLaunchEnvironmentResolving = PassthroughResolver()
    ) -> ClaudeNativeProcessSessionController {
        ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: resolver
        )
    }

    func testApplicationProofRequiresReadyTransportIncludingNilSettings() async throws {
        let controller = applicationController()
        let absent = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        XCTAssertEqual(absent, .notReady)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let ready = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = ready else { return XCTFail("Ready no-override policy must be proven") }
        _ = try await controller.sendUserMessage("ordinary", configuration: proof)
        XCTAssertEqual(writes.count, 1)
    }

    func testUnchangedConfigurationReusesProofWithoutProviderIO() async throws {
        let controller = applicationController()
        let controls = WrittenLines()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: { _ in
            controls.append(Data())
            return [:]
        }, write: { writes.append($0) })
        let first = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        let repeated = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        XCTAssertEqual(repeated, first, "Unchanged desired configuration must reuse its current proof")
        XCTAssertEqual(controls.count, 1, "No provider round trip for an unchanged ordinary turn")
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .low)
        XCTAssertEqual(controls.count, 3, "Changed model and Auto effort each require application")
        XCTAssertEqual(writes.count, 0)
    }

    @AgentSessionActor
    func testFirstOrdinarySendWaitsForColdInitializationAndReusesLaunchProof() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let controls = WrittenLines()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: false, controlRequest: { request in
            if request["subtype"] as? String == "initialize" { return await gate.respond() }
            if request["subtype"] as? String == "apply_flag_settings" { controls.append(Data()) }
            return [:]
        }, write: { writes.append($0) })
        var legacyPathReads = 0
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, workspacePath: { _ in
            legacyPathReads += 1
            return "/not-the-originating-request"
        })
        guard let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID)
        else { return XCTFail("Missing original restored writer") }
        let launchInput = try AgentProviderLaunchInput(
            origin: writer.scope.admit(session: session), workspace: .init(fallbackWorkspacePath: nil),
            bindings: [], resourcesAreCurrent: { true }
        )
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "first ordinary turn", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false, providerLaunchInput: launchInput
            )
        }
        defer { send.cancel()
            gate.resume()
        }
        // The ordinary send has entered production startOrResume, but initialize is still pending.
        try await gate.waitUntilEntered()
        XCTAssertEqual(writes.count, 0)
        XCTAssertEqual(controls.count, 0)
        gate.resume()
        let outcome = await send.value
        XCTAssertEqual(outcome, .sent, "The first turn must deliver without retry after initialization")
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(controls.count, 1, "Reuse launch-time application; do not add a live-update round trip")
        XCTAssertEqual(legacyPathReads, 0, "Canonical nil launch paths and synchronous mismatch checks must never consult the visible fallback")
    }

    func testApplicationACKSupersessionCannotReleasePromptEvenForSameValueOrABA() async throws {
        for interveningModels in [["A"], ["B", "A"]] {
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
            )
            let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high) }
            defer { first.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            var latest: NativeAgentRuntimeConfigurationApplication = .notReady
            for model in interveningModels {
                latest = try await controller.applyModelAndEffortWithProof(model: model, effortLevel: .high)
            }
            gate.resume()
            let superseded = try await first.value
            XCTAssertEqual(superseded, .appliedButSuperseded)
            XCTAssertEqual(writes.count, 0)
            guard case let .applied(proof) = latest else { return XCTFail("Latest application must be current") }
            do {
                _ = try await controller.sendUserMessage("tainted", configuration: proof)
                XCTFail("A landed stale write must invalidate even the newer proof")
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
            XCTAssertEqual(writes.count, 0)
            guard case let .applied(restored) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
            else { return XCTFail("The next turn must re-establish its configuration") }
            _ = try await controller.sendUserMessage("current", configuration: restored)
            XCTAssertEqual(writes.count, 1)
        }
    }

    func testPhysicalWriteRejectsProofAfterChangedIntentAndProcessReplacement() async throws {
        let controller = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        guard case let .applied(first) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        else { return XCTFail("Missing initial proof") }
        guard case let .applied(second) = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        else { return XCTFail("Missing replacement proof") }
        do {
            _ = try await controller.sendUserMessage("stale", configuration: first)
            XCTFail("Changed configuration must invalidate an older proof")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        do {
            _ = try await controller.sendUserMessage("old process", configuration: second)
            XCTFail("A prior transport proof must not survive generation reset")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        XCTAssertEqual(writes.count, 0)
    }

    private actor GatedResolver: ClaudeCodeLaunchEnvironmentResolving {
        let gate: ApplicationGate
        let rejectFirst: Bool
        private var calls = 0
        init(gate: ApplicationGate, rejectFirst: Bool = false) {
            self.gate = gate
            self.rejectFirst = rejectFirst
        }

        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            calls += 1
            let reject = rejectFirst && calls == 1
            _ = await gate.respond()
            if reject { throw ResolverError.unsupportedModel }
            return ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    func testSupersessionDuringResolutionNeverWritesStaleSettings() async throws {
        let gate = ApplicationGate()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: GatedResolver(gate: gate)
        )
        let writes = WrittenLines()
        let controls = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true,
            controlRequest: { _ in controls.append(Data())
                return [:]
            },
            write: { writes.append($0) }
        )
        let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high) }
        defer { first.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        let latest = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        gate.resume()
        let stale = try await first.value
        XCTAssertEqual(stale, .superseded)
        XCTAssertEqual(controls.count, 2, "The delayed A intent must not write settings after B→A")
        XCTAssertEqual(writes.count, 0)
        guard case let .applied(proof) = latest else { return XCTFail("Missing latest proof") }
        _ = try await controller.sendUserMessage("current", configuration: proof)
        XCTAssertEqual(writes.count, 1)
    }

    func testSupersededResolutionErrorReturnsSuperseded() async throws {
        let gate = ApplicationGate()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: GatedResolver(gate: gate, rejectFirst: true)
        )
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .low) }
        defer { first.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .low)
        gate.resume()
        let result = try await first.value
        XCTAssertEqual(result, .superseded, "Resolution failures must be generation-fenced too")
        XCTAssertEqual(writes.count, 0)
    }

    func testRejectedApplicationInvalidatesEarlierProofWithoutChangingSessionIdentity() async throws {
        let controller = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        guard case let .applied(proof) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        else { return XCTFail("Missing proof") }
        await controller.test_setConfigurationControlRequest { _ in throw ResolverError.unsupportedModel }
        do {
            _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
            XCTFail("Expected rejection")
        } catch let failure as NativeAgentRuntimeConfigurationFailure {
            guard case ResolverError.unsupportedModel = failure.underlyingError else {
                return XCTFail("Unexpected underlying application error: \(failure.underlyingError)")
            }
        }
        do {
            try await controller.applyModelAndEffort(model: "B", effortLevel: .high)
            XCTFail("Legacy updates must still expose their original error")
        } catch ResolverError.unsupportedModel {}
        do {
            _ = try await controller.sendUserMessage("stale after rejection", configuration: proof)
            XCTFail("Rejected intent still invalidates prior application")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        let identity = await controller.currentSessionRef()
        XCTAssertEqual(identity.sessionID, "application-proof-session")
        XCTAssertEqual(writes.count, 0)
    }

    @AgentSessionActor
    private func ordinaryTurnFixture(
        controller: ClaudeNativeProcessSessionController,
        replacement: ClaudeNativeProcessSessionController? = nil,
        workspacePath: @escaping @AgentSessionActor (AgentTabSession) throws -> String? = { _ in nil }
    ) throws -> (ClaudeAgentModeCoordinator, AgentTabSession, ClaudeNativeSessionIntent) {
        var creations = 0
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: workspacePath,
            claudeControllerFactory: { _, _, _, _ in
                creations += 1
                return creations == 1 ? controller : (replacement ?? controller)
            }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5:high"
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        addTeardownBlock { await AgentSessionActor.run { scope.replaceSessions([:]) } }
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The restored conversation must be ready before exercising native configuration."
        )
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.native-application-proof")
        return (coordinator, session, .runAttempt(ownership: ownership, runID: runID))
    }

    @AgentSessionActor
    func testOrdinarySendWaitsForModelAndEffortACKAndRejectsChangedModelWithSameEffort() async throws {
        for changeModel in [false, true] {
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
            )
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            let send = Task {
                await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "ordinary", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
            }
            defer { send.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            XCTAssertEqual(writes.count, 0, "An ordinary turn must await application even without Auto")
            if changeModel { session.selectedModelRaw = "claude-sonnet-4-6:high" }
            gate.resume()
            let outcome = await send.value
            XCTAssertEqual(outcome, changeModel ? .superseded : .sent)
            XCTAssertEqual(writes.count, changeModel ? 0 : 1)
            XCTAssertEqual(session.providerSessionID, "application-proof-session")
            XCTAssertTrue(session.claudeController === controller)
        }
    }

    @AgentSessionActor
    func testOrdinarySendRejectsSameValueSupersessionDuringACK() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
        )
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
        }
        defer { send.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: session.selectedModelRaw, effortLevel: .high)
        gate.resume()
        let outcome = await send.value
        guard case .failed = outcome else { return XCTFail("Superseded application cannot release the prompt") }
        XCTAssertEqual(writes.count, 0)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @AgentSessionActor
    func testOrdinaryApplicationFailurePreservesIdentityAndDoesNotPrompt() async throws {
        for failure in [NativeAgentRuntimeControllerError.invalidControlResponse("rejected")] {
            let controller = applicationController()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in throw failure }, write: { writes.append($0) }
            )
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            let outcome = await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
            guard case .failed = outcome else { return XCTFail("Expected pre-prompt failure, got \(outcome)") }
            XCTAssertEqual(writes.count, 0)
            XCTAssertEqual(session.providerSessionID, "application-proof-session")
            XCTAssertTrue(session.claudeController === controller)
        }
    }

    @AgentSessionActor
    func testComposerModelSwitchRequiringRestartDeliversWithoutRetry() async throws {
        let controller = applicationController()
        let replacement = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: { _ in
            throw NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart
        }, write: { writes.append($0) })
        await replacement.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, replacement: replacement)
        let ready = await coordinator.test_ensureClaudeNativeSession(session: session, intent: intent)
        XCTAssertEqual(ready, .ready)
        session.selectedModelRaw = "claude-sonnet-4-6:high"
        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "ordinary after model switch", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(session.claudeController === replacement)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @AgentSessionActor
    func testAnnouncementWritesOnlyPresenceAndLeavesParkedNoteUnattempted() async throws {
        let controller = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID)
        else { return XCTFail("Missing original restored writer") }
        let observation = AgentRunDispatchObservation(announcement: .init(state: .away, origin: .inactivity(minutes: 5)))
        let launch = try AgentProviderLaunchInput(
            origin: writer.scope.admit(session: session), workspace: .init(fallbackWorkspacePath: nil),
            bindings: [], resourcesAreCurrent: { true }
        ).retainingDispatchAuthority(AgentDispatchFence(isOperatorAnnouncement: true) { true }, observation: observation)
        var state = session.selfCompactState
        guard case let .scheduled(note) = state.reserve(
            note: "keep this note", idempotencyKey: "announcement", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes
        ) else { return XCTFail("Expected note reservation") }
        state.active?.phase = .parked
        state.active?.compactTurnSucceeded = true
        session.selfCompactState = state

        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false, providerLaunchInput: launch
        )
        observation.finish()
        let dispatch = await observation.outcome()
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(dispatch, .dispatched)
        XCTAssertEqual(writes.count, 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let message = try XCTUnwrap(frame["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["text"] as? String }, [#"<operator_presence state="away" announced="true" reason="inactivity" idle_minutes="5" />"#])
        XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID.requestID, note.id)
        XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, false)
    }

    @AgentSessionActor
    func testParkedNoteProofRefusalIsUnattemptedAndRetryableButWriteFailureIsUnknown() async throws {
        // Only the typed entry refusal is definitely unsent; a writer's CancellationError is not.
        for (invalidateProof, cancelBeforeWrite, writerThrowsCancellation) in [
            (true, false, false), (false, true, false), (false, false, false), (false, false, true)
        ] {
            let isPreWriteRefusal = invalidateProof || cancelBeforeWrite
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(initialized: true, write: {
                writes.append($0)
                if writerThrowsCancellation { throw CancellationError() }
                if !isPreWriteRefusal { throw NativeAgentRuntimeControllerError.inputWriteFailed("uncertain write") }
            })
            await controller.test_setBeforeConfigurationSend { _ = await gate.respond() }
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            var notAttempted = 0
            var failed = 0
            var accepted = 0
            coordinator.installHostCapabilities(.init(
                isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
                decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in notAttempted += 1 },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in failed += 1 },
                acceptAgentSessionLinkPromptClaim: { _, _, _ in accepted += 1 }
            ), providerBindingService: AgentModeProviderBindingService())
            var state = session.selfCompactState
            guard case let .scheduled(noteAttempt) = state.reserve(note: "keep this exact note", idempotencyKey: "proof-race", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes)
            else { return XCTFail("Expected parked note reservation") }
            let noteID = noteAttempt.id
            state.active?.phase = .parked
            state.active?.compactTurnSucceeded = true
            session.selfCompactState = state
            let auditID = UUID()
            session.pendingTurnRuntimeAnchors.append(.init(userItemID: auditID, userSequenceIndex: 0, startedAt: Date()))
            let disabled = AgentAutomationTurnAudit.Feature(configured: false, eligible: false, judgmentRequested: false, decision: .disabled)
            session.appendAutomationAudit(.init(turnID: auditID, createdAt: Date(), router: disabled, autoEffort: disabled))
            let send = Task {
                await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "ordinary", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
            }
            defer { send.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, true)
            XCTAssertEqual(writes.count, 0)
            if invalidateProof {
                _ = try await controller.applyModelAndEffortWithProof(model: "claude-sonnet-4-6:high", effortLevel: .high)
            }
            if cancelBeforeWrite { send.cancel() }
            gate.resume()
            let outcome = await send.value
            guard case .failed = outcome else { return XCTFail("Expected send refusal/failure") }
            XCTAssertEqual(accepted, 0)
            XCTAssertEqual(notAttempted, isPreWriteRefusal ? 1 : 0)
            XCTAssertEqual(failed, isPreWriteRefusal ? 0 : 1)
            XCTAssertEqual(writes.count, isPreWriteRefusal ? 0 : 1)
            XCTAssertEqual(session.automationTurnAudit.last?.providerDispatchAttempted, !isPreWriteRefusal)
            XCTAssertEqual(session.automationTurnAudit.last?.providerTurnAccepted, false)
            if isPreWriteRefusal {
                XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID.requestID, noteID)
                XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, false)
                XCTAssertEqual(session.selfCompactState.active?.note, "keep this exact note")
                XCTAssertNil(session.selfCompactState.latest)
                let retry = await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "retry", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
                XCTAssertEqual(retry, .sent)
                XCTAssertEqual(writes.count, 1)
                XCTAssertEqual(accepted, 1)
                XCTAssertEqual(session.selfCompactState.latest?.requestID, noteID)
                XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .prepended)
            } else {
                XCTAssertNil(session.selfCompactState.parkedNote)
                XCTAssertEqual(session.selfCompactState.latest?.outcome, .deliveryUnknown)
                XCTAssertEqual(session.selfCompactState.latest?.recoveryNote, "keep this exact note")
            }
        }
    }

    @AgentSessionActor
    func testLaunchSettingsChangeDuringApplicationRelaunchesAndDelivers() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
        )
        let replacement = applicationController()
        await replacement.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, replacement: replacement)
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
        }
        defer {
            send.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        let launch = try XCTUnwrap(coordinator.test_controllerLaunchSettings(for: session))
        coordinator.test_setControllerLaunchSettings(.init(
            runtimeVariant: launch.runtimeVariant, workspacePath: "/changed-during-application",
            permissionMode: launch.permissionMode, allowNativeBashTool: launch.allowNativeBashTool,
            mcpStrictMode: launch.mcpStrictMode
        ), for: session)
        gate.resume()
        let outcome = await send.value
        XCTAssertEqual(outcome, .sent, "A launch mismatch must relaunch and deliver without a user retry")
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(session.claudeController === replacement)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @AgentSessionActor
    func testProductionFactoryAdapterAndControlResponseGateConfigurationProof() async throws {
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
        let runID = UUID(), tabID = UUID()
        let client = "claude-controller-cleanup-\(UUID().uuidString)"
        let manager = ServerNetworkManager.shared
        let runtime = ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: route.identity.routeID,
            launchSettings: .init(
                runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
                allowNativeBashTool: nil, mcpStrictMode: nil
            )
        )
        let adapter = try XCTUnwrap(runtime as? ClaudeCompatibleNativeSessionAdapter)
        let underlying = await adapter.test_processController()
        let controller = try XCTUnwrap(underlying, "The production factory must wrap the proof-capable process controller")
        addTeardownBlock {
            await runtime.shutdown()
            await route.close()
        }
        let installed = await manager.installClientConnectionPolicy(
            for: client, windowID: route.identity.routeID, restrictedTools: [], runID: runID,
            purpose: .agentModeRun, routingOwner: route
        )
        let originalCleanup = try XCTUnwrap(installed)
        let retained = await adapter.retainRoutingCleanup(originalCleanup)
        XCTAssertTrue(retained)
        let originalPIDRegistrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: originalCleanup)
        await originalPIDRegistrar.register(12345, client, runID)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: nil, write: { writes.append($0) })
        for (index, reject) in [true, false].enumerated() {
            let application = Task {
                try await runtime.applyModelAndEffortWithProof(model: "claude-opus-5-5:high", effortLevel: .low)
            }
            defer { application.cancel() }
            try await AsyncTestWait.waitUntil("configuration request \(index) on production adapter wire") {
                writes.count > index
            }
            let frame = try XCTUnwrap(writes.line(at: index))
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            XCTAssertEqual(request["type"] as? String, "control_request")
            let body = try XCTUnwrap(request["request"] as? [String: Any])
            XCTAssertEqual(body["subtype"] as? String, "apply_flag_settings")
            let settings = try XCTUnwrap(body["settings"] as? [String: Any])
            XCTAssertEqual(settings["model"] as? String, "claude-opus-5-5")
            XCTAssertEqual(settings["effortLevel"] as? String, "low")
            let requestID = try XCTUnwrap(request["request_id"] as? String)
            let response = try (
                reject
                    ? ClaudeSDKProtocolCodec.encodeControlResponseError(requestID: requestID, error: "rejected")
                    : ClaudeSDKProtocolCodec.encodeControlResponseSuccess(requestID: requestID)
            )
            await controller.test_receiveConfigurationResponseLine(response)
            if reject {
                do {
                    _ = try await application.value
                    XCTFail("A production error response cannot certify application")
                } catch let failure as NativeAgentRuntimeConfigurationFailure {
                    guard case NativeAgentRuntimeControllerError.invalidControlResponse = failure.underlyingError else {
                        return XCTFail("Unexpected underlying ACK error: \(failure.underlyingError)")
                    }
                }
                XCTAssertEqual(writes.count, 1, "Only the settings request was written")
            } else {
                guard case let .applied(proof) = try await application.value else { return XCTFail("Missing ACK proof") }
                _ = try await runtime.sendUserMessage("ordinary", configuration: proof)
                try await AsyncTestWait.waitUntil("user message on production adapter wire") { writes.count == 3 }
                let userFrame = try XCTUnwrap(writes.line(at: 2))
                let user = try XCTUnwrap(JSONSerialization.jsonObject(with: userFrame) as? [String: Any])
                XCTAssertEqual(user["type"] as? String, "user")
                XCTAssertEqual(writes.count, 3, "Two settings requests followed by one user write")
            }
        }
        await route.close()
        let successorRoute = MCPHostRouteResources(identity: route.identity, coordinator: nil)
        let successorRuntime = ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: route.identity.routeID,
            launchSettings: .init(
                runtimeVariant: .standard,
                workspacePath: nil,
                permissionMode: nil,
                allowNativeBashTool: nil,
                mcpStrictMode: nil
            )
        )
        addTeardownBlock {
            await successorRuntime.shutdown()
            await successorRoute.close()
        }
        let successor = try XCTUnwrap(successorRuntime as? ClaudeCompatibleNativeSessionAdapter)
        let replacement = await manager.installClientConnectionPolicy(
            for: client, windowID: route.identity.routeID, restrictedTools: ["edit_file"], runID: runID,
            purpose: .agentModeRun, routingOwner: successorRoute
        )
        let successorCleanup = try XCTUnwrap(replacement)
        let successorPIDRegistrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: successorCleanup)
        await successorPIDRegistrar.register(12345, client, runID)
        await originalPIDRegistrar.clear(12345, client, runID)
        await originalPIDRegistrar.register(12346, client, runID)
        let successorPIDs = await manager.debugExpectedAgentPIDs(for: client, runID: runID)
        XCTAssertEqual(successorPIDs, [12345], "Delayed original registration/clear cannot change a successor's reused PID")
        let successorRetained = await successor.retainRoutingCleanup(successorCleanup)
        XCTAssertTrue(successorRetained)
        let wrongIncarnationHandoff = await adapter.retainRoutingCleanup(successorCleanup)
        XCTAssertFalse(wrongIncarnationHandoff, "Matching numeric IDs cannot transfer cleanup from a reopened route")
        await runtime.shutdown()
        await runtime.shutdown()
        XCTAssertTrue(originalCleanup.isConsumed)
        XCTAssertFalse(successorCleanup.isConsumed)
        let survivingPolicy = await manager.debugRunPolicyState(for: runID)
        XCTAssertEqual(survivingPolicy?.restrictedTools, ["edit_file"])
        let lateHandoff = await adapter.retainRoutingCleanup(successorCleanup)
        XCTAssertFalse(lateHandoff)
        await successorRuntime.shutdown()
        XCTAssertTrue(successorCleanup.isConsumed)
        let finalPolicy = await manager.debugRunPolicyState(for: runID)
        XCTAssertNil(finalPolicy)
        let finalPIDs = await manager.debugExpectedAgentPIDs(for: client, runID: runID)
        XCTAssertTrue(finalPIDs.isEmpty)
    }

    func testRepoPromptPermissionAutoApprovalAndAllowPayloadPreserveToolUseID() throws {
        let repoPromptPayload: [String: Any] = [
            "tool_name": "mcp__\(ownServer)__read_file",
            "tool_use_id": "toolu_read_1",
            "input": ["path": "Sources/App.swift"],
            "permission_suggestions": [["type": "tool", "name": "mcp__\(ownServer)__read_file"]]
        ]

        let match = try XCTUnwrap(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "mcp__\(ownServer)__read_file",
            requestPayload: repoPromptPayload
        ))
        XCTAssertEqual(match.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.topLevelToolName.rawValue)
        XCTAssertEqual(match.normalizedToolName, "read_file")

        let allowOnce = ClaudeNativeProcessSessionController.allowPermissionResponsePayload(pendingRequest: repoPromptPayload)
        XCTAssertEqual(allowOnce["behavior"] as? String, "allow")
        XCTAssertEqual(allowOnce["toolUseID"] as? String, "toolu_read_1")
        XCTAssertNil(allowOnce["updatedPermissions"])
        XCTAssertEqual((allowOnce["updatedInput"] as? [String: Any])?["path"] as? String, "Sources/App.swift")

        // A RepoPrompt permission suggestion must not authorize a different actual invocation.
        XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "Bash",
            requestPayload: [
                "permission_suggestions": [["rules": [["toolName": "mcp__\(ownServer)__read_file"]]]]
            ]
        ))

        for (tool, operation) in [
            ("agent_session_link", "list"),
            ("self_compact", "context"),
            ("manage_worktree", "list")
        ] {
            let toolUseID = "toolu_\(tool)"
            let qualifiedTool = "mcp__\(ownServer)__\(tool)"
            let payload: [String: Any] = [
                "tool_name": qualifiedTool,
                "tool_use_id": toolUseID,
                "input": ["op": operation]
            ]
            XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
                toolName: tool,
                requestPayload: ["tool_name": tool, "input": ["op": operation]]
            ), "bare top-level name without provenance: \(tool)")
            let match = ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
                toolName: qualifiedTool,
                requestPayload: payload
            )
            XCTAssertEqual(match?.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.topLevelToolName.rawValue, tool)
            XCTAssertEqual(match?.normalizedToolName, tool, tool)

            let response = ClaudeNativeProcessSessionController.allowPermissionResponsePayload(pendingRequest: payload)
            XCTAssertEqual(response["behavior"] as? String, "allow", tool)
            XCTAssertEqual(response["toolUseID"] as? String, toolUseID, tool)
            XCTAssertEqual((response["updatedInput"] as? [String: Any])?["op"] as? String, operation, tool)
            XCTAssertNil(response["updatedPermissions"], tool)
        }

        let metadataMatch = ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "",
            requestPayload: ["server_name": ownServer]
        )
        XCTAssertEqual(metadataMatch?.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.serverIdentifier.rawValue)
        XCTAssertEqual(metadataMatch?.serverIdentifier, ownServer)
        XCTAssertNil(metadataMatch?.normalizedToolName)

        XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "Bash",
            requestPayload: ["input": ["command": "rm -rf /tmp/example"]]
        ))
    }

    /// Issue #1243: a bare RepoPrompt tool name in request metadata must not auto-approve a
    /// request that another MCP server owns. Codex elicitation/permission auto-accept uses the
    /// same matcher with `requestToolName: nil`, so a nil match means Codex does not auto-accept.
    func testRepoPromptPermissionAutoApprovalRequiresRepoPromptProvenance() {
        let toolNames = MCPDomainToolCatalog.orderedToolNames
        XCTAssertTrue(toolNames.contains("manage_worktree"))
        XCTAssertTrue(toolNames.contains("agent_session_link"))
        XCTAssertTrue(toolNames.contains("self_compact"))

        for tool in toolNames {
            let foreignPayloads: [[String: Any]] = [
                ["serverName": "OtherServer", "request": ["_meta": ["tool_title": tool]]],
                ["server_name": "OtherServer", "name": tool],
                ["request": ["_meta": ["connector_name": "OtherServer", "tool_title": tool]]],
                ["serverName": "OtherServer", "request": ["_meta": ["tool_title": "mcp__\(ownServer)__\(tool)"]]],
                ["serverName": "OtherServer", "tool_name": tool]
            ]
            for payload in foreignPayloads {
                XCTAssertNil(
                    MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: nil, requestPayload: payload),
                    "foreign server payload must not match: \(tool) \(payload)"
                )
                XCTAssertNil(
                    MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: tool, requestPayload: payload),
                    "foreign server payload must not match with top-level name: \(tool)"
                )
            }

            // Bare nested names without any server provenance do not auto-approve.
            XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_title": tool]]]
            ), tool)
            // Free-text descriptions are not tool-name candidates.
            XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_description": "mcp__\(ownServer)__\(tool)"]]]
            ), tool)

            // Positive controls: RepoPrompt server identifier or a server-prefixed name.
            let serverMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["serverName": ownServer, "request": ["_meta": ["tool_title": tool]]]
            )
            XCTAssertEqual(serverMatch?.source, .nestedToolName, tool)
            XCTAssertEqual(serverMatch?.normalizedToolName, tool, tool)

            let connectorMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["connector_name": ownServer, "tool_title": tool]]]
            )
            XCTAssertEqual(connectorMatch?.normalizedToolName, tool, tool)

            let prefixedMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_title": "mcp__\(ownServer)__\(tool)"]]]
            )
            XCTAssertEqual(prefixedMatch?.source, .nestedToolName, tool)

            let grokMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["serverName": RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName, "name": tool]
            )
            XCTAssertNotNil(grokMatch, tool)

            // Look-alike server names that merely contain the RepoPrompt server name are foreign.
            for lookAlike in ["Not\(ownServer)", "\(ownServer)-evil", "evil.\(ownServer.lowercased())", "\(ownServer)X"] {
                XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                    requestToolName: nil,
                    requestPayload: ["serverName": lookAlike, "request": ["_meta": ["tool_title": tool]]]
                ), "\(lookAlike) \(tool)")
            }
        }

        XCTAssertTrue(MCPIntegrationHelper.isRepoPromptServerIdentifier(" \(ownServer.lowercased()) "))
        XCTAssertTrue(MCPIntegrationHelper.isRepoPromptServerIdentifier(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName))
        XCTAssertFalse(MCPIntegrationHelper.isRepoPromptServerIdentifier("Not\(ownServer)"))
        XCTAssertFalse(MCPIntegrationHelper.isRepoPromptServerIdentifier("\(ownServer) MCP Server"))
    }

    /// Issue #1243 review follow-ups: display labels, permission suggestions, foreign qualified
    /// actual tool names, and server-field aliases must not grant RepoPrompt provenance.
    func testRepoPromptPermissionAutoApprovalRejectsLabelAndSuggestionProvenance() {
        func match(_ toolName: String?, _ payload: [String: Any]) -> MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch? {
            MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: toolName, requestPayload: payload)
        }

        // Unanchored / look-alike labels.
        for title in [
            "\(ownServer)-evil: git",
            "\(ownServer) anything: manage_worktree",
            "Other \(ownServer) MCP Server: git",
            "Unrelated operation (\(ownServer) MCP Server)",
            "printf '(\(ownServer) MCP Server)'"
        ] {
            XCTAssertNil(match(title, ["toolCall": ["title": title, "kind": "execute"], "title": title]), title)
        }

        // Anchored labels naming a catalog tool still match.
        XCTAssertEqual(match("read_file (\(ownServer) MCP Server)", [:])?.normalizedToolName, "read_file")
        XCTAssertEqual(match("\(ownServer): git", [:])?.normalizedToolName, "git")
        XCTAssertEqual(match("\(ownServer) MCP Server: git", [:])?.normalizedToolName, "git")

        // Foreign qualified actual tool cannot borrow a RepoPrompt suggestion or nested name.
        XCTAssertNil(match("mcp__OtherServer__delete_files", [
            "tool_name": "mcp__OtherServer__delete_files",
            "permission_suggestions": [["rules": [["toolName": "mcp__\(ownServer)__git"]]]]
        ]))
        XCTAssertNil(match("mcp__OtherServer__delete_files", [
            "request": ["_meta": ["tool_title": "mcp__\(ownServer)__git"]]
        ]))
        XCTAssertNil(match(nil, [
            "name": "mcp__OtherServer__git",
            "request": ["_meta": ["tool_title": "mcp__\(ownServer)__git"]]
        ]))

        // Server-field aliases recognized by the Codex parser also veto.
        for key in ["mcpServerName", "mcp_server_name"] {
            XCTAssertNil(match(nil, [key: "OtherServer", "request": ["_meta": ["tool_title": "mcp__\(ownServer)__git"]]]), key)
            XCTAssertNil(match(nil, ["request": [key: "OtherServer", "_meta": ["tool_title": "mcp__\(ownServer)__git"]]]), key)
            XCTAssertNotNil(match(nil, [key: ownServer, "request": ["_meta": ["tool_title": "git"]]]), key)
        }
    }

    func testCodexMCPElicitationAutoAcceptRequiresRepoPromptProvenance() {
        // Reported shape and flattened upstream shape from a foreign server.
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "OtherServer",
            "request": ["_meta": ["tool_title": "manage_worktree"]]
        ]))
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "OtherServer",
            "_meta": ["tool_title": "git"],
            "message": "Allow git?"
        ]))
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "request": ["_meta": ["tool_title": "git"]]
        ]))
        // Genuine RepoPrompt elicitation still auto-accepts.
        XCTAssertTrue(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": ownServer,
            "request": ["_meta": ["tool_title": "manage_worktree"]]
        ]))
        XCTAssertTrue(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": ownServer,
            "message": "Approve?"
        ]))
    }
}

final class ClaudeNativeRunnerSettlementTests: XCTestCase {
    @AgentSessionActor
    func testGroupedCompletionTraversesRealRunnerConsumer() async throws {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = harness.makeSession(agent: .claudeCode)
        await harness.host.test_installLiveSession(session)
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let owner = session.beginRunAttempt(source: "correlation-consumer-test")
        let b = UUID(), c = UUID(), d = UUID()
        session.claudeExpectedTurnIDs = [b, c, d]
        let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.test_runtimeHost.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
        let partial = await runner.testConsumeQuietEvents([.turnsCompleted(turnIDs: [b, c], status: .completed)], session: session, runID: runID, owner: owner)
        XCTAssertFalse(partial)
        XCTAssertEqual(session.claudeExpectedTurnIDs, [d])
        let terminal = await runner.testConsumeQuietEvents([.turnsCompleted(turnIDs: [d], status: .completed)], session: session, runID: runID, owner: owner)
        XCTAssertTrue(terminal)
    }

    @AgentSessionActor
    func testRunnerRetainsStrongestUnprotectedOutcomeAcrossCompletionOrders() async throws {
        typealias Status = NativeAgentRuntimeTurnStatus
        let cases: [(Status, Status, Status)] = [
            (.failed, .completed, .failed), (.completed, .failed, .failed),
            (.cancelled, .completed, .cancelled), (.completed, .cancelled, .cancelled),
            (.failed, .cancelled, .failed), (.cancelled, .failed, .failed)
        ]
        for (first, second, expected) in cases {
            let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
            let session = harness.makeSession(agent: .claudeCode)
            await harness.host.test_installLiveSession(session)
            let runID = UUID()
            session.installRunID(runID)
            session.runState = .running
            let owner = session.beginRunAttempt(source: "mixed-outcome-consumer-test")
            let b = UUID(), c = UUID()
            session.claudeExpectedTurnIDs = [b, c]
            let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.test_runtimeHost.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            let actual = await runner.testConsumeTurnStatus([
                .turnsCompleted(turnIDs: [b], status: first),
                .turnsCompleted(turnIDs: [c], status: second)
            ], session: session, runID: runID, owner: owner)
            switch (actual, expected) {
            case (.failed, .failed), (.cancelled, .cancelled): break
            default: XCTFail("Outcomes \(first), \(second) must settle as \(expected), not \(actual)")
            }
            XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty, "One consumer invocation must settle both inputs")
        }
    }

    @AgentSessionActor
    func testRunnerExcludesProtectedPredecessorOutcomesFromAggregate() async throws {
        let predecessorStatuses: [NativeAgentRuntimeTurnStatus] = [.failed, .cancelled]
        for explicitlyProtected in [true, false] {
            for predecessorStatus in predecessorStatuses {
                let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
                let session = harness.makeSession(agent: .claudeCode)
                await harness.host.test_installLiveSession(session)
                let runID = UUID()
                session.installRunID(runID)
                session.runState = .running
                let owner = session.beginRunAttempt(source: "protected-outcome-consumer-test")
                let predecessor = UUID(), b = UUID(), c = UUID()
                session.claudeExpectedTurnIDs = [predecessor, b, c]
                if explicitlyProtected { session.claudeSupersedingProtectedTurnIDs = [predecessor] }
                session.pendingSupersedingTurnCompletions = 1
                let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.test_runtimeHost.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
                let actual = await runner.testConsumeTurnStatus([
                    .turnsCompleted(turnIDs: [predecessor], status: predecessorStatus),
                    .turnsCompleted(turnIDs: [b], status: .completed),
                    .turnsCompleted(turnIDs: [c], status: .completed)
                ], session: session, runID: runID, owner: owner)
                if case .completed = actual {} else {
                    XCTFail("Protected predecessor \(predecessorStatus) must not poison successful replacements")
                }
                XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
                XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty)
                XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)
            }
        }
    }

    @AgentSessionActor
    func testRunnerSettlesGroupBeforeTerminalDecision() async {
        let b = UUID(), c = UUID(), d = UUID()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.claudeExpectedTurnIDs = [b, c, d]
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b, c], session: session), false)
        XCTAssertEqual(session.claudeExpectedTurnIDs, [d])
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([c, d], session: session), true)
        session.claudeExpectedTurnIDs = [b, c]
        session.claudeSupersedingProtectedTurnIDs = [b]
        session.pendingSupersedingTurnCompletions = 1
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b, c], session: session), true)
        XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertNil(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b], session: session))
        session.claudeExpectedTurnIDs = [b, c]
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b], session: session, waitForAllUnprotected: false), true, "Legacy settlement keeps its prior first-unprotected boundary")
    }
}

@AgentSessionActor
final class ClaudeNativeProviderTurnLifecycleTests: XCTestCase {
    private struct Fixture {
        let harness: AgentSessionLinkRunnerHarness
        let session: AgentTabSession
        let controller: ClaudeNativeProcessSessionController
        let listener: ClaudeControllerEventListener
    }

    private func fixture(
        mcp: Bool = false,
        config: ClaudeCodeAgentConfig = .discovery(commandName: "/usr/bin/false"),
        write: @escaping @Sendable (Data) throws -> Void = { _ in }
    ) async throws -> Fixture {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = await harness.host.session(for: UUID())
        // A live provider conversation already has a persistent runtime writer, whether or
        // not its turn is MCP-controlled. Unbound local creation is covered separately.
        let persistentSessionID = UUID()
        XCTAssertNil(harness.host.test_runtimeScope.bindingRejection(persistentSessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: persistentSessionID, workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertNotNil(try harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: persistentSessionID))
        let controlledSessionID = mcp ? persistentSessionID : nil
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        session.runState = .completed
        let runID = UUID()
        session.installRunID(runID)
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: runID, tabID: session.tabID, windowID: 1, workspacePath: nil,
            config: config
        )
        await controller.test_installConfigurationTransport(write: write)
        session.claudeController = controller
        if let id = controlledSessionID {
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id,
                activationID: UUID(),
                writerIdentity: controlWriterIdentity(for: session),
                registration: registration,
                currentEpoch: nil,
                preparedEpoch: nil,
                pendingEpochTransition: nil,
                originatingConnectionID: nil,
                interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true,
                forceAutoEditEnabled: false,
                autoEditEnabledBeforeOverride: false,
                taskLabelKind: .pair, autoEditOverride: nil
            )
        }
        let installed = await harness.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: session)
        let listener = try XCTUnwrap(installed)
        try await feed(["type": "system", "subtype": "init", "claude_code_version": "2.1.292", "capabilities": ["msg_lifecycle_v1"]], controller)
        return Fixture(harness: harness, session: session, controller: controller, listener: listener)
    }

    private func cleanup(_ fixture: Fixture) async {
        await fixture.harness.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(fixture.session)
        if let context = fixture.session.mcpControlContext { await AgentRunSessionStore.cleanup(registration: context.registration) }
        fixture.harness.host.test_mcp.test_afterEpochBegan = nil
    }

    private func feed(_ payload: [String: Any], _ controller: ClaudeNativeProcessSessionController) async throws {
        try await controller.test_receiveConfigurationResponseLine(JSONSerialization.data(withJSONObject: payload))
    }

    private func assistant(_ text: String) -> [String: Any] {
        ["type": "assistant", "message": ["id": UUID().uuidString, "role": "assistant", "content": [["type": "text", "text": text]]]]
    }

    private func result(_ text: String = "done") -> [String: Any] {
        ["type": "result", "subtype": "success", "result": text, "usage": ["input_tokens": 5, "output_tokens": 7]]
    }

    private func until(_ message: String, timeout: Duration = .seconds(5), _ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate(), ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(predicate(), message)
    }

    private func untilAsync(_ message: String, timeout: Duration = .seconds(5), _ predicate: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while await !predicate(), ContinuousClock.now < deadline {
            await Task.yield()
        }
        let satisfied = await predicate()
        XCTAssertTrue(satisfied, message)
    }

    func testTwoProviderAttemptsKeepProcessAndPublishRelatedEpochsWithoutUserRows() async throws {
        let f = try await fixture(mcp: true)
        let runID = f.session.runID
        var epochs: [AgentRunTurnEpoch] = []
        for index in 0 ..< 2 {
            try await feed(assistant("provider-\(index)"), f.controller)
            await until("provider work adopts") { f.session.runState == .running }
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            try epochs.append(XCTUnwrap(owner.turnEpoch))
            XCTAssertEqual(f.session.runID, runID)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, 0)
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            if case .none = f.session.terminalAnchor(for: owner) {} else { XCTFail("Pure provider attempt has no user anchor") }
            try await feed(result("provider-final-\(index)"), f.controller)
            await until("terminal publication completes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
            guard case .accepted = f.session.runLifecycle.lastTerminalPublicationResult else { XCTFail("Epoch must accept exactly one terminal")
                break
            }
            XCTAssertNil(f.session.agentTask)
            XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
        }
        XCTAssertEqual(epochs.count, 2)
        XCTAssertNotEqual(epochs.first?.id, epochs.last?.id)
        XCTAssertEqual(epochs.map(\.transitionKind), [.relatedFollowUp, .relatedFollowUp])
        XCTAssertEqual(epochs.first?.continuityGeneration, epochs.last?.continuityGeneration)
        XCTAssertTrue(f.session.items.contains { $0.text.contains("provider-final-0") })
        XCTAssertTrue(f.session.items.contains { $0.text.contains("provider-final-1") })
        XCTAssertFalse(f.listener.isBusy)
        await cleanup(f)
    }

    func testFinalOnlyProviderReplyDoesNotReplaceCompletedAssistant() async throws {
        let f = try await fixture()
        f.session.appendItem(.user("earlier question", sequenceIndex: f.session.nextSequenceIndex))
        let previous = AgentChatItem.assistant("earlier answer", sequenceIndex: f.session.nextSequenceIndex)
        f.session.appendItem(previous)
        let providerInput = UUID()
        try await feed(["type": "command_lifecycle", "state": "started", "command_uuid": providerInput.uuidString], f.controller)
        await until("provider turn is adopted") { f.session.runState == .running }
        try await feed([
            "type": "result", "subtype": "success", "result": "new provider answer",
            "user_message_uuid": providerInput.uuidString
        ], f.controller)
        await until("provider attempt completes") { f.session.runState == .completed && f.session.agentTask == nil }
        XCTAssertEqual(f.session.items.first(where: { $0.id == previous.id })?.text, previous.text)
        XCTAssertEqual(f.session.items.count(where: { $0.kind == .user }), 1)
        let answers = f.session.items.filter { $0.kind == .assistant }
        XCTAssertEqual(answers.count, 2)
        XCTAssertNotEqual(answers.last?.id, previous.id)
        XCTAssertEqual(answers.last?.text, "new provider answer")
        await cleanup(f)
    }

    func testApprovalFirstAdoptsBeforePermissionAndStopRetiresListener() async throws {
        let f = try await fixture(config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default"))
        try await feed(["type": "control_request", "request_id": "permission-first", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("Approval-first cannot hang invisibly") { f.session.runState == .waitingForApproval }
        if case let .claudeControl(receipt) = f.session.pendingApproval?.requestID {
            XCTAssertNotNil(UUID(uuidString: receipt))
        } else { XCTFail("Expected an opaque Claude approval response receipt") }
        XCTAssertEqual(f.session.pendingApproval?.itemID, "permission-first")
        XCTAssertNotNil(f.session.activeRunOwnership)
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID, completion: .terminalTeardownCompleted)
        XCTAssertEqual(f.session.runState, .cancelled)
        XCTAssertNil(f.session.claudeController)
        XCTAssertNil(f.listener.subscription)
        XCTAssertFalse(f.listener.isBusy)
        try await feed(assistant("late"), f.controller)
        XCTAssertEqual(f.session.runState, .cancelled)
        await cleanup(f)
    }

    func testMCPSafeDefaultsRejectsClaudeSessionGrantAndAllowsOneRequest() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(mcp: true, config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default"), write: { writes.append($0) })
        f.session.permissionProfile = .mcpSafeDefaults
        func permission(_ id: String) -> [String: Any] {
            ["type": "control_request", "request_id": id, "request": [
                "subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"],
                "permission_suggestions": [["type": "addRules", "destination": "userSettings"]]
            ]]
        }
        try await feed(permission("first"), f.controller)
        await until("First request is presented for approval") { f.session.pendingApproval?.itemID == "first" }
        let first = try XCTUnwrap(f.session.pendingApproval)
        let host = f.harness.host
        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let interaction = try XCTUnwrap(host.test_mcp.mcpPendingInteraction(for: f.session))
        XCTAssertEqual(interaction.id, first.id)
        XCTAssertEqual(interaction.options.map(\.label), ["accept", "decline", "cancel"])
        let command = try XCTUnwrap(host.test_runtimeHost.w25RuntimeCommandSync(sessionID: sessionID))
        let interactions = try XCTUnwrap(host.test_interactions)
        XCTAssertFalse(interactions.submitApprovalDecision(
            command: command, requestID: first.id, decision: .acceptForSession, rememberExplicitSessionApproval: true
        ))
        XCTAssertEqual(f.session.pendingApproval?.id, first.id)
        XCTAssertEqual(writes.count, 0)

        let dispatch = try await host.mcpResolvePendingInteraction(
            sessionID: sessionID, interactionID: first.id,
            payload: .init(
                suppliedArgumentNames: ["response"], text: "accept", skip: false,
                responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:]
            )
        )
        XCTAssertNil(dispatch)
        await until("Provider receives the one-time decision") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(envelope["request_id"] as? String, "first")
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertNil(response["updatedPermissions"])

        try await feed(permission("second"), f.controller)
        await until("Same tool still needs a fresh approval") { f.session.pendingApproval?.itemID == "second" }
        XCTAssertEqual(writes.count, 1, "Safe Defaults must not remember the tool locally")
        await cleanup(f)
    }

    func testNoiseSubagentsAndReconnectWithoutReplayDoNotCreateAttempts() async throws {
        let f = try await fixture()
        let historical = AgentChatItem.error("persisted history", sequenceIndex: f.session.nextSequenceIndex)
        f.session.appendItem(historical)
        var child = assistant("child")
        child["parent_tool_use_id"] = "parent-tool"
        for frame in [child, ["type": "system", "subtype": "task_notification"], ["type": "system", "subtype": "task_progress"], ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "orphan", "content": "tool output"]]]]] {
            try await feed(frame, f.controller)
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertEqual(f.session.items.map(\.id), [historical.id])
        let repeated = await f.harness.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(repeated === f.listener)
        await f.controller.resetEventsStreamForNewRun()
        let replacement = await f.harness.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(replacement === f.listener)
        XCTAssertEqual(f.session.items.map(\.id), [historical.id])
        try await feed(assistant("new live work"), f.controller)
        try await feed(result("new live work final"), f.controller)
        await until("Only live work is admitted") { f.session.lastTerminalCommitRevision != nil }
        XCTAssertEqual(f.session.items.count(where: { $0.text.contains("new live work") }), 1)
        await cleanup(f)
    }

    func testSameChunkTailSurvivesTerminalAndAttemptCancellationDoesNotKillReader() async throws {
        let f = try await fixture()
        try await feed(assistant("one"), f.controller)
        await until("first starts") { f.session.runState == .running }
        let first = f.session.activeRunOwnership
        // A single controller ingress hop leaves no runner scheduling opportunity between frames.
        let frames = try [result("one-final"), assistant("two"), result("two-final")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(frames)
        await until("next execution survives unread-tail handback") { f.session.lastTerminalCommitRevision?.ownership != first && f.session.lastTerminalCommitRevision != nil && f.session.runState == .completed }
        XCTAssertTrue(f.session.items.contains { $0.text.contains("one") })
        XCTAssertTrue(f.session.items.contains { $0.text.contains("two") })
        XCTAssertNil(f.listener.subscription)
        await cleanup(f)
    }

    func testConsumedProviderStartKeepsHostAttemptAliveThroughDeferredCompletion() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        var deliveredStart = false
        listener.test_onDelivery = { event in
            if case .providerTurnStarted = event { deliveredStart = true }
        }
        // The controller has already resolved A, but its completion is deferred until idle/fallback.
        await controller.emit(.stream(.init(type: "final_content", text: "host answer")))
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U's start was consumed by A's inbox") { deliveredStart }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A's completion is consumed") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive, "U must retain an owner after A completes")
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("provider-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("U's approval is presented") { session.runState == .waitingForApproval }
        XCTAssertEqual(session.pendingApproval?.requestID, .claudeControl("provider-approval"))
        await controller.emit(.stream(.init(type: "final_content", text: "provider output")))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("provider work settles once") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text == "host answer" })
        XCTAssertEqual(session.items.count(where: { $0.text.contains("provider output") }), 1)
        XCTAssertEqual(session.items.count(where: { $0.kind == .assistant }), 2)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testChainedConsumedProviderStartsKeepTheSameOwner() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider start is consumed") { session.claudeExpectedTurnIDs.contains(firstProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("host result is retained for provider work") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await until("second provider start is consumed") { session.claudeExpectedTurnIDs.contains(secondProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
        await until("first provider completion is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("second provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.count(where: { $0.kind == .assistant && $0.text == "second provider answer" }), 1)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStaleManagedResourceAdmissionDoesNotRestoreTheLocalClaudeSibling() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let initial = AgentChatItem.user("host input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(initial)
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: initial.text,
            initialMessageForRun: initial.text, attachments: [], initialUserItemID: initial.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let originalMessages = await controller.sentMessages
        h.host.test_runtimeHost.w25StoreDraftText(tabID: session.tabID, text: "private composer", acknowledgingThrough: 0) { _, _ in }
        let managedRow = AgentChatItem.user(
            "unsent direction", sequenceIndex: session.nextSequenceIndex,
            crossSessionAttribution: .init(sourceSessionID: UUID(), sourceName: "Observer", linkID: UUID())
        )
        session.appendItem(managedRow)
        session.pendingClaudeSteeringInstructions.append(.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: managedRow.text, attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: managedRow.id, createdAt: Date(),
            runtimeInputAdmission: .init(isCurrent: { false }, ownsCleanup: { true })
        ))
        try queueSteer("healthy local sibling", in: session, service: service)
        session.pendingNonCodexUserInputTokenQueue = [11, 17]
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await session.claudeSteeringFlushTask?.task.value
        let sent = await controller.sentMessages
        XCTAssertEqual(sent, originalMessages + ["healthy local sibling"])
        XCTAssertEqual(h.host.test_drafts.text(for: session.tabID), "private composer")
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertFalse(session.items.contains { $0.id == managedRow.id }, "The managed message never reached the provider")
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testWithdrawnClaudeFlushCannotRecoverOrClearItsReplacement() async throws {
        for releaseThrows in [false, true] {
            let (h, session, controller, _) = try await spyFixture()
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let originalOwner = try XCTUnwrap(session.activeRunOwnership)
            let originalMessages = await controller.sentMessages
            let firstGate = Gate(), secondGate = Gate()
            let waits = OSAllocatedUnfairLock(initialState: 0)
            h.host.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = {
                let count = waits.withLock { value in
                    value += 1
                    return value
                }
                if count == 1 {
                    await firstGate.wait()
                    if releaseThrows { throw CancellationError() }
                } else {
                    await secondGate.wait()
                }
            }
            addTeardownBlock { @AgentSessionActor in
                firstGate.open()
                secondGate.open()
                h.host.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = nil
                await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
            }

            try queueSteer("withdrawn draft", in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [17]
            let acceptedFirst = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(acceptedFirst)
            await until("first flush is held") { firstGate.isWaiting }
            let first = try XCTUnwrap(session.claudeSteeringFlushTask)
            service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
            XCTAssertNil(session.claudeSteeringFlushTask)
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            XCTAssertEqual(session.draftText, "withdrawn draft")
            XCTAssertEqual(session.activeRunOwnership, originalOwner, "Withdraw alone does not end the attempt")

            try queueSteer("replacement B", in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [29]
            let acceptedSecond = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(acceptedSecond)
            await until("replacement flush is held") { secondGate.isWaiting }
            let second = try XCTUnwrap(session.claudeSteeringFlushTask)
            let replacementQueue = session.pendingClaudeSteeringInstructions
            XCTAssertNotEqual(first.id, second.id)
            firstGate.open()
            await first.task.value
            XCTAssertEqual(session.claudeSteeringFlushTask?.id, second.id)
            XCTAssertEqual(session.pendingClaudeSteeringInstructions, replacementQueue)
            XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [29])
            XCTAssertEqual(session.draftText, "withdrawn draft", "Old recovery must not prepend the replacement")
            let messagesBeforeRelease = await controller.sentMessages
            XCTAssertEqual(messagesBeforeRelease, originalMessages, "Only the installed flush may release B")

            await controller.setTurnInFlight(false)
            secondGate.open()
            await second.task.value
            let messages = await controller.sentMessages
            XCTAssertEqual(messages, originalMessages + ["replacement B"])
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            XCTAssertNil(session.claudeSteeringFlushTask)
            h.host.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = nil
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testClaudeSteeringPreparationKeepsRecoverableInputUntilAdmission() async throws {
        for withdraw in [false, true] {
            let (h, session, controller, _) = try await spyFixture()
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let originalMessages = await controller.sentMessages
            let gate = Gate()
            let catalog = h.host.test_runtimeHost.w25_resolvedSkillCatalog()
            catalog.markDirty()
            catalog.test_beforePublish = { await gate.wait() }
            addTeardownBlock { @AgentSessionActor in
                gate.open()
                catalog.test_beforePublish = nil
                await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
            }
            session.pendingHandoff = .init(payload: "<forked_session>Retained continuity</forked_session>", createdAt: Date())
            let draft = "/fixture-skill prepared steer"
            try queueSteer(draft, in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [17]
            let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("real skill discovery is held") { gate.isWaiting }
            let first = try XCTUnwrap(session.claudeSteeringFlushTask)
            XCTAssertEqual(session.pendingClaudeSteeringInstructions.map(\.draftText), [draft])
            XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [17])
            XCTAssertFalse(session.pendingHandoff.isStagedForSend)
            if withdraw {
                service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
                XCTAssertEqual(session.draftText, draft)
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            }
            catalog.test_beforePublish = nil
            await controller.setTurnInFlight(false)
            gate.open()
            await first.task.value
            let messages = await controller.sentMessages
            if withdraw {
                XCTAssertEqual(messages, originalMessages)
                XCTAssertFalse(session.pendingHandoff.isStagedForSend, "Refused discovery must not stage handoff continuity")
                XCTAssertTrue(session.pendingHandoff.hasPayload)
                XCTAssertEqual(session.draftText, draft)
                // The next installed drain can use the retained handoff exactly once.
                try queueSteer("replacement B", in: session, service: service)
                let replacementAccepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
                XCTAssertTrue(replacementAccepted)
                let replacement = try XCTUnwrap(session.claudeSteeringFlushTask)
                await replacement.task.value
                let replacementMessages = await controller.sentMessages
                XCTAssertEqual(replacementMessages.count, originalMessages.count + 1)
                XCTAssertTrue(try XCTUnwrap(replacementMessages.last).contains("replacement B"))
                XCTAssertTrue(try XCTUnwrap(replacementMessages.last).contains("Retained continuity"))
            } else {
                XCTAssertEqual(messages.count, originalMessages.count + 1)
                XCTAssertTrue(try XCTUnwrap(messages.last).contains(draft))
                XCTAssertTrue(try XCTUnwrap(messages.last).contains("Retained continuity"))
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            }
            XCTAssertNil(session.claudeSteeringFlushTask)
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testSteeringRetainedProviderSuccessorDoesNotCancelReplacement() async throws {
        for successorFinishesBeforeSend in [true, false] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let providerID = UUID()
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
            await until("host completion is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            await controller.setTurnInFlight(true)
            await controller.setInterruptedTurnID(providerID)
            let gate = Gate()
            await controller.setSendSuspension { await gate.wait() }
            try queueSteer("replacement B", in: session, service: h.service)
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("replacement write is held") { gate.isWaiting }
            if successorFinishesBeforeSend {
                await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
                await until("interrupted provider completes") { !session.claudeExpectedTurnIDs.contains(providerID) }
                XCTAssertTrue(session.runState.isActive)
            }
            gate.open()
            await until("replacement input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            if !successorFinishesBeforeSend {
                await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
                await until("interrupted provider completes") { !session.claudeExpectedTurnIDs.contains(providerID) }
                XCTAssertTrue(session.runState.isActive)
            }
            await controller.completeLastTurn(status: .completed)
            await until("replacement completes") { session.runState == .completed && session.agentTask == nil }
            XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testAcceptedReplacementSurvivesQueuedNoWriteSteerAfterProviderCancellation() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("A registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U starts inside A's inbox") { session.claudeExpectedTurnIDs.contains(providerID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A completes while U remains") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(providerID))
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        try queueSteer("replacement B", in: session, service: h.service)
        let acceptedB = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedB)
        await until("B registers") { !session.claudeExpectedTurnIDs.subtracting([providerID]).isEmpty }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting([providerID]).first)
        let gate = Gate()
        h.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in await gate.wait()
                return .unavailable
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.test_runtimeHost.providerBindingService)
        try queueSteer("refused C", in: session, service: h.service)
        let acceptedC = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedC)
        await until("C protects B while waiting on route") {
            gate.isWaiting && session.claudeSupersedingProtectedTurnIDs.contains(replacementID)
        }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("B result is consumed") { !session.claudeExpectedTurnIDs.contains(replacementID) }
        XCTAssertTrue(session.runState.isActive)
        gate.open()
        await until("refused C releases B") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Only A and B were written")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testQueuedSteerBeforeReplacementRegistrationCannotRestoreProviderCancellation() async throws {
        for heldWhileQueued in [true, false] {
            try await assertRefusedSteerReleasesOnlyItsReplacement(heldWhileQueued: heldWhileQueued)
        }
    }

    /// C is refused by its route wait while still queued, or later at its send.
    private func assertRefusedSteerReleasesOnlyItsReplacement(heldWhileQueued: Bool) async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("A registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U starts inside A's inbox") { session.claudeExpectedTurnIDs.contains(providerID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A completes while U remains") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.setTurnInFlight(true)
        let sendGate = Gate()
        await controller.setSendSuspension { await sendGate.wait() }
        try queueSteer("replacement B", in: session, service: service)
        let acceptedB = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedB)
        await until("B send is held before registration") { sendGate.isWaiting }
        let preparationGate = Gate()
        if !heldWhileQueued { h.host.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = { await preparationGate.wait() } }
        defer { h.host.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = nil }
        h.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, routeWait in
                // Only the queued step may wait for a route.
                guard routeWait != nil else { return .unavailable }
                guard heldWhileQueued else { return .notRequired }
                await preparationGate.wait()
                return .unavailable
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.test_runtimeHost.providerBindingService)
        try queueSteer("refused C", in: session, service: service)
        let acceptedC = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedC)
        XCTAssertTrue(
            session.pendingClaudeSteeringInstructions.last?.supersedingProtectedTurnIDs.contains(providerID) == true,
            "C claims U before B is accepted"
        )
        sendGate.open()
        await until("B registers and C waits before interrupt") {
            preparationGate.isWaiting && !session.claudeExpectedTurnIDs.subtracting([providerID]).isEmpty
        }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting([providerID]).first)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(replacementID))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("U and B results are consumed") { session.claudeExpectedTurnIDs.isEmpty }
        await controller.setTurnInFlight(false)
        preparationGate.open()
        await until("refused C releases only B") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Only A and B were written")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testProviderStartAfterReplacementWriteSurvivesDeferredCompletion() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("host result is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(firstProviderID)
        try queueSteer("replacement B", in: session, service: h.service)
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("replacement input is registered") {
            !session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).isEmpty
        }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).first)
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .cancelled))
        await until("interrupted provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        await controller.emit(.stream(.init(type: "final_content", text: "replacement answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("replacement completion is retained for later provider work") {
            !session.claudeExpectedTurnIDs.contains(replacementID)
        }
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(secondProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "later provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("later provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["replacement answer", "later provider answer"])
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testAdoptedProviderFinalOnlySuccessorKeepsBothAnswers() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider turn is adopted") { session.runState == .running }
        await controller.emit(.stream(.init(type: "final_content", text: "first provider answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await until("second provider start is consumed") { session.claudeExpectedTurnIDs.contains(secondProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
        await until("first provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("second provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["first provider answer", "second provider answer"])
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testQueuedSteerDoesNotMergeAdoptedProviderFinalOnlyAnswers() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider turn is adopted") { session.runState == .running }
        try queueSteer("queued replacement", in: session, service: h.service)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(firstProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "first provider answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await until("both final-only answers are visible") {
            session.items.count(where: { $0.kind == .assistant }) == 2
        }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["first provider answer", "second provider answer"])
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testLaterProviderFailureOrCancellationOutranksDeferredHostSuccess() async throws {
        for status: NativeAgentRuntimeTurnStatus in [.failed, .cancelled] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let providerID = UUID()
            await controller.emit(.stream(.init(type: "final_content", text: "host answer")))
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
            await until("host result is retained for later provider work") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            await controller.emit(.turnsCompleted(turnIDs: [providerID], status: status))
            await until("later provider result publishes") { session.agentTask == nil }
            XCTAssertEqual(session.runState, status == .failed ? .failed : .cancelled)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testDeferredEmptyHostResultSeparatesLaterProviderDelta() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.stream(.init(type: "content", text: "host partial")))
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("deferred A is consumed") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.emit(.stream(.init(type: "content", text: "provider continuation")))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("later provider settles") { session.agentTask == nil }
        let answers = session.items.filter { $0.kind == .assistant }
        XCTAssertEqual(answers.map(\.text), ["host partial", "provider continuation"])
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testRefusedEpochDeniesPendingApprovalAndRecordsOnce() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(mcp: true, write: { writes.append($0) })
        let context = try XCTUnwrap(f.session.mcpControlContext)
        // Replace the store registration without replacing the captured control activation.
        let successor = await AgentRunSessionStore.register(sessionID: context.sessionID)
        try await feed(["type": "control_request", "request_id": "refused-permission", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("failed preparation cancels exact provider work") { f.session.claudeController == nil }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        await until("refused permission is explicitly denied") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        XCTAssertEqual(frame["type"] as? String, "control_response")
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "refused-permission")
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "deny")
        XCTAssertEqual(decision["interrupt"] as? Bool, true)
        XCTAssertEqual(f.session.items.count(where: { $0.text == "RepoPrompt stopped Claude work because it could not attach it to this session." }), 1)
        await AgentRunSessionStore.cleanup(registration: successor)
        await cleanup(f)
    }

    @AgentSessionActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        var isWaiting: Bool {
            continuation != nil
        }

        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func spyFixture(replacement: MonitorFakeNativeController? = nil, mcp: Bool = false) async throws -> (AgentSessionLinkRunnerHarness, AgentTabSession, MonitorFakeNativeController, ClaudeControllerEventListener) {
        let controller = MonitorFakeNativeController()
        let tabID = UUID()
        var creations = 0
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, claudeControllerFactory: { _, _, _, _ in
            creations += 1
            return creations > 1 ? replacement ?? controller : controller
        }, initialWorkspaceTabID: tabID)
        // Local composer startup needs the real workspace carrier as well as a restored writer.
        // Reuse the existing positive runner fixture instead of inventing a detached workspace ID.
        let session = try await harness.makeBoundSession(agent: .claudeCode, tabID: tabID)
        let persistentSessionID = try XCTUnwrap(session.activeAgentSessionID)
        let activeWorkspaceID = await MainActor.run { harness.host.workspaceManager?.activeWorkspaceID }
        XCTAssertEqual(session.persistentSessionBindingIdentity?.workspaceID, activeWorkspaceID)
        XCTAssertNotNil(try harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: persistentSessionID))
        let controlledSessionID = mcp ? persistentSessionID : nil
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        session.runState = .completed
        let runID = UUID()
        session.installRunID(runID)
        session.providerSessionID = "monitor-native-session"
        let outcome = await harness.host.test_runtimeHost.claudeCoordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(runID: runID, providerSessionID: "monitor-native-session", currency: session.persistentBindingTransitionToken()))
        XCTAssertEqual(outcome, .ready)
        let installed = await harness.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: session)
        if let id = controlledSessionID {
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration,
                currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                originatingConnectionID: nil, interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil
            )
        }
        return try (harness, session, controller, XCTUnwrap(installed))
    }

    private func queueSteer(
        _ text: String, in session: AgentTabSession, service: AgentModeRunService,
        files: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment] = []
    ) throws {
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let row = AgentChatItem.user(text, attachments: files, taggedFileAttachments: tags, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let id = UUID()
        session.pendingClaudeSteeringInstructions.append(.init(
            id: id,
            targetRunID: session.runID,
            targetRunAttemptID: owner.attemptID,
            providerText: text,
            attachments: files,
            taggedFileAttachments: tags,
            draftText: text,
            optimisticUserItemID: row.id,
            createdAt: Date()
        ))
        service.protectCurrentClaudeTurnForAcceptedSteeringIfNeeded(session: session, steeringID: id)
    }

    func testViewModelAdoptionRaceAugmentsLocalAttachmentOnceAndDoesNotConvertLaneWake() async throws {
        let (h, session, controller, _) = try await spyFixture(mcp: true)
        let gate = Gate()
        h.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider epoch preparation is held") { gate.isWaiting }
        let row = AgentChatItem.user("local race input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let attachmentURL = "https://example.invalid/synthesized-attachment.png"
        let attachment = AgentFileAttachment(source: .url(attachmentURL), title: "synthetic attachment")
        let localOutcome = AgentRunStartOutcomeRecorder()
        let local = Task {
            await h.host.startAgentRun(
                tabID: session.tabID, initialMessage: row.text, attachments: [attachment],
                directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
                startOutcome: localOutcome
            )
        }
        let laneOutcome = AgentRunStartOutcomeRecorder()
        let lane = Task {
            await h.host.startAgentRun(tabID: session.tabID, initialMessage: "", directStartOptions: .laneUpdate(wakeID: UUID()), startOutcome: laneOutcome)
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        gate.open()
        _ = await local.value
        _ = await lane.value
        await until("one local steer completes the adopted owner") { session.runState == .completed && session.agentTask == nil }
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.components(separatedBy: attachmentURL).count, 2, "The attachment is rendered exactly once")
        XCTAssertTrue(messages.first?.contains(row.text) == true)
        XCTAssertEqual(localOutcome.outcome, .accepted)
        XCTAssertFalse(laneOutcome.outcome.didStart)
        XCTAssertEqual(session.items.count { $0.kind == .user }, 1, "The lane wake must not create a synthetic input")
        let owner = try XCTUnwrap(session.lastTerminalCommitRevision?.ownership)
        if case let .exact(id) = session.terminalAnchor(for: owner) { XCTAssertEqual(id, row.id) } else { XCTFail("The transferred real user row owns the terminal anchor") }
        h.host.test_mcp.test_afterEpochBegan = nil
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        if let context = session.mcpControlContext { await AgentRunSessionStore.cleanup(registration: context.registration) }
    }

    func testAdoptedLocalStartSteersWithoutConsumingFollowUpEstimates() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider adopted") { session.runState == .running && listener.adoptionTask == nil }

        let adoptedOwner = try XCTUnwrap(session.activeRunOwnership)
        // MCP owns the steering drain until both later submissions have been admitted.
        session.isMCPInstructionDispatchInProgress = true
        let row = AgentChatItem.user("Direct input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder()
        await h.host.startAgentRun(
            tabID: session.tabID, initialMessage: row.text,
            directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
            startOutcome: outcome
        )
        XCTAssertEqual(outcome.outcome, .accepted)
        session.runState = .waitingForApproval
        let first = String(repeating: "first", count: 5)
        let second = String(repeating: "second", count: 13)
        for message in [first, second] {
            let submitted = await h.host.submitUserTurn(text: message, tabID: session.tabID)
            XCTAssertEqual(submitted, .submitted)
        }
        XCTAssertEqual(session.pendingInstructions.map(\.providerText), [first, second])

        session.runState = .running
        session.isMCPInstructionDispatchInProgress = false
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await session.claudeSteeringFlushTask?.task.value
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains(row.text) == true)
        await controller.setTurnInFlight(false)
        await controller.completeLastTurn()
        await until("first follow-up owns the next Claude turn") {
            session.activeRunOwnership != nil && session.activeRunOwnership != adoptedOwner && !session.claudeExpectedTurnIDs.isEmpty
        }
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.last?.contains(first) == true)
        XCTAssertEqual(session.pendingInstructions.map(\.providerText), [second])
        XCTAssertEqual(session.providerSessionID, "monitor-native-session")
        XCTAssertEqual(session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, AgentSessionUsageRuntime.estimateRuntimeTokens(for: first))
        XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [AgentSessionUsageRuntime.estimateRuntimeTokens(for: second)])
        await h.host.cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testFileBearingStartupRejectsStaleClaudeEventsWithoutAddingTranscriptError() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let scope = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: binding.sessionID)).writer.scope
        let workspaceID = binding.workspaceID
        let links = try XCTUnwrap(scope.linkExecution)
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        let row = AgentChatItem.user("Unsent input", attachments: [attachment], sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder()
        var preparations = 0
        var successor: AgentRunOwnership?
        let environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { workspaceID },
            prepareSession: { exact in
                preparations += 1
                guard preparations == 2 else { return }
                XCTAssertTrue(listener.isCurrent())
                XCTAssertNotNil(listener.subscription, "Startup has already reserved the original events")
                exact.installRunID(UUID())
                successor = exact.beginRunAttempt(source: "test.claude.successor")
                exact.runState = .running
                XCTAssertFalse(listener.isCurrent())
            },
            availabilityFailure: { _ in nil },
            bindSession: { _ in .init(sessionID: binding.sessionID, creation: nil) },
            providerSwitchRefusal: { _ in "Unexpected switch" },
            input: AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog()),
            workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
            composition: {
                XCTFail("The stale startup must not reach the provider")
                return h.composition
            }
        )
        let result = await scope.startup.start(
            session: session, initialMessage: row.text, attachments: [attachment],
            directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
            startOutcome: outcome, claudeCoordinator: h.host.test_runtimeHost.claudeCoordinator, links: links, environment: environment
        )
        if case let .preDispatchRejected(message)? = result {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Unsent files need a pre-dispatch rejection for composer recovery")
        }
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(session.activeRunOwnership, try XCTUnwrap(successor))
        XCTAssertEqual(session.items.map(\.id), [row.id])
        let sends = await controller.sentMessages
        XCTAssertTrue(sends.isEmpty)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testAlreadyAdoptedLocalSendSteersAndCompetingStartupCannotClaimAcceptance() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider adoption has already finished") { session.runState == .running && listener.adoptionTask == nil }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let refused = AgentRunStartOutcomeRecorder()
        try await h.host.test_composeRunService(h.service).startRun(tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "contending startup", initialMessageForRun: "contending startup", attachments: [], startOutcome: refused)
        XCTAssertFalse(refused.outcome.didStart, "Another active owner must not overwrite a startup refusal as accepted")
        XCTAssertEqual(session.activeRunOwnership, owner)
        let row = AgentChatItem.user("local after adoption", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        let accepted = AgentRunStartOutcomeRecorder()
        _ = await h.host.startAgentRun(tabID: session.tabID, initialMessage: row.text, directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id), startOutcome: accepted)
        await until("late local send completes the adopted owner") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(accepted.outcome.didStart)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.contains(row.text) == true)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testSupersededProviderAdoptionDetachesTerminalAdapterAndJoinsBeforeRestart() async throws {
        for action in ["restart", "replacement", "stop"] {
            let runID = UUID(), tabID = UUID()
            let settings = ClaudeControllerLaunchSettings(
                runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
                allowNativeBashTool: nil, mcpStrictMode: nil
            )
            let original = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(runID: runID, tabID: tabID, windowID: 1, launchSettings: settings) as? ClaudeCompatibleNativeSessionAdapter)
            let replacement = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(runID: runID, tabID: tabID, windowID: 1, launchSettings: settings) as? ClaudeCompatibleNativeSessionAdapter)
            let originalProcess = await original.test_processController()
            let process = try XCTUnwrap(originalProcess)
            let replacementProcess = await replacement.test_processController()
            let nextProcess = try XCTUnwrap(replacementProcess)
            await process.test_installConfigurationTransport(write: { _ in })
            await nextProcess.test_installConfigurationTransport(write: { _ in })
            var creations = 0
            let h = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, claudeControllerFactory: { _, _, _, _ in
                creations += 1
                return creations == 1 ? original : replacement
            }, initialWorkspaceTabID: tabID)
            let session = try await h.makeBoundSession(agent: .claudeCode, tabID: tabID)
            session.runState = .completed
            session.installRunID(runID)
            session.providerSessionID = "application-proof-session"
            let coordinator = h.host.test_runtimeHost.claudeCoordinator
            let initial = await coordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(runID: runID, providerSessionID: "application-proof-session", currency: session.persistentBindingTransitionToken()))
            XCTAssertEqual(initial, .ready)
            XCTAssertTrue(session.claudeController === original)
            let installed = await coordinator.test_installEventListener(for: session)
            let listener = try XCTUnwrap(installed)
            let id = try XCTUnwrap(session.activeAgentSessionID)
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration,
                currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                originatingConnectionID: nil, interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil
            )
            let epoch = Gate(), shutdown = Gate()
            defer { epoch.open()
                shutdown.open()
                h.host.test_mcp.test_afterEpochBegan = nil
            }
            addTeardownBlock {
                await coordinator.shutdownClaudeSession(session)
                await original.shutdown()
                await replacement.shutdown()
                await AgentRunSessionStore.cleanup(registration: registration)
            }
            try await feed(["type": "system", "subtype": "init", "claude_code_version": "2.1.292", "capabilities": ["msg_lifecycle_v1"]], process)
            h.host.test_mcp.test_afterEpochBegan = { await epoch.wait() }
            await process.test_setBeforeShutdownCompletion { await shutdown.wait() }
            try await feed(assistant("unadopted production-adapter work"), process)
            await until("actual provider adoption waits at epoch preparation") { epoch.isWaiting }
            let adoption = try XCTUnwrap(listener.adoptionTask)
            let command = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: id))
            let sessions = command.writer.scope.sessions
            command.writer.scope.replaceSessions([:])
            command.writer.scope.replaceSessions(sessions)
            let successor = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: id))
            XCTAssertNotEqual(successor.writer.identity, command.writer.identity)
            session.providerSessionID = "successor-conversation"
            session.mcpFollowUpRunPending = true
            if action == "replacement" { session.claudeController = replacement }
            epoch.open()
            await until("actual original shutdown producer is held") { shutdown.isWaiting }
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertEqual(session.providerSessionID, "successor-conversation")
            XCTAssertTrue(session.mcpFollowUpRunPending, "Stale adoption cannot overwrite successor follow-up state")
            if action == "replacement" {
                XCTAssertTrue(session.claudeController === replacement)
                let alive = await replacement.hasActiveSession
                XCTAssertTrue(alive, "Old retirement cannot shut down the successor adapter")
                shutdown.open()
                await adoption.value
                XCTAssertTrue(session.claudeController === replacement)
                XCTAssertEqual(session.providerSessionID, "successor-conversation")
            } else {
                XCTAssertNil(session.claudeController, "A terminal adapter must be detached before its first shutdown await")
                XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session), "A later start must join the exact old producer")
                if action == "stop" {
                    let fence = AgentRunStartStopFence(session: session)
                    var returned = false
                    let stop = Task { await h.host.cancelAgentRun(tabID: tabID)
                        returned = true
                    }
                    await until("Stop advances its admission fence") { !fence.permitsStart(of: session) }
                    XCTAssertFalse(returned, "Stop must join the superseded producer even after its listener retired")
                    shutdown.open()
                    await stop.value
                    await adoption.value
                    XCTAssertNil(session.claudeController)
                    XCTAssertEqual(session.providerSessionID, "successor-conversation", "An unadopted producer cannot transfer identity after Stop")
                    XCTAssertEqual(creations, 1)
                } else {
                    let owner = session.beginRunAttempt(source: "superseded-adapter-restart")
                    session.runState = .running
                    var entered = false, returned = false
                    let restart = Task {
                        entered = true
                        let outcome = await coordinator.test_ensureClaudeNativeSession(session: session, intent: .runAttempt(ownership: owner, runID: runID))
                        returned = true
                        return outcome
                    }
                    await until("the next start enters while old shutdown is held") { entered }
                    XCTAssertFalse(returned)
                    XCTAssertEqual(creations, 1, "Replacement construction must wait for actual original producer cleanup")
                    XCTAssertNil(session.claudeController)
                    shutdown.open()
                    await adoption.value
                    let ready = await restart.value
                    XCTAssertEqual(ready, .ready, "The next start must construct a fresh adapter, not reuse a terminal one")
                    XCTAssertEqual(creations, 2)
                    XCTAssertTrue(session.claudeController === replacement)
                    XCTAssertEqual(session.activeRunOwnership, owner)
                    let restarted = await replacement.hasActiveSession
                    XCTAssertTrue(restarted)
                }
            }
            do {
                _ = try await original.startOrResume(existingSessionID: nil, model: nil, effortLevel: nil, systemPromptOverride: nil)
                XCTFail("The original adapter must stay terminal; do not clear its shutdown latch")
            } catch is CancellationError {} catch { XCTFail("Unexpected original-adapter error: \(error)") }
        }
    }

    func testSwitchOffDuringEpochPreparationRefusesProviderAdoption() async throws {
        let f = try await fixture(mcp: true)
        let gate = Gate()
        f.harness.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
        defer {
            gate.open()
            f.harness.host.test_mcp.test_afterEpochBegan = nil
        }
        try await feed(assistant("held before adoption"), f.controller)
        await until("epoch held before switch") { gate.isWaiting }
        let adoption = try XCTUnwrap(f.listener.adoptionTask)
        await MainActor.run { _ = GlobalSettingsStore.shared.setFeatures([.claudeCode: false]) }
        gate.open()
        await adoption.value
        await MainActor.run { _ = GlobalSettingsStore.shared.setFeatures([.claudeCode: true]) }
        XCTAssertNil(f.listener.subscription)
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertNil(f.session.agentTask)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.session.runState, .failed)
        await cleanup(f)
    }

    func testProviderAdoptionCannotCrossWriterIncarnationsDuringEpochPreparation() async throws {
        for change in ["reacquire", "replaceController", "retire"] {
            let retires = change == "retire"
            let replacement = change == "replaceController" ? MonitorFakeNativeController() : nil
            let f = try await fixture(mcp: true)
            let command = try XCTUnwrap(f.harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
            let writer = command.writer
            let binding = f.session.currentRestorationBindingToken
            let gate = Gate()
            f.harness.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
            defer { gate.open()
                f.harness.host.test_mcp.test_afterEpochBegan = nil
            }
            try await feed(assistant("provider work held at epoch acknowledgement"), f.controller)
            await until("provider epoch preparation is held") { gate.isWaiting }
            let adoption = try XCTUnwrap(f.listener.adoptionTask)
            XCTAssertTrue(f.session.mcpFollowUpRunPending)
            if retires {
                writer.scope.beginRetirement()
            } else {
                let sessions = writer.scope.sessions
                writer.scope.replaceSessions([:])
                writer.scope.replaceSessions(sessions)
                let successor = try XCTUnwrap(f.harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: writer.identity.sessionID))
                XCTAssertNotEqual(successor.writer.identity, writer.identity)
                // This now belongs to the successor, even with copied binding/context values.
                f.session.mcpFollowUpRunPending = true
                if let replacement { f.session.claudeController = replacement }
            }
            XCTAssertFalse(command.isCurrent)
            XCTAssertEqual(f.session.currentRestorationBindingToken, binding)
            gate.open()
            await adoption.value
            XCTAssertNil(f.session.activeRunOwnership)
            XCTAssertNil(f.listener.subscription)
            XCTAssertNil(f.session.agentTask)
            XCTAssertEqual(
                f.session.runState,
                retires ? .failed : .completed,
                "The still-current retiring writer may refuse; a successor must not receive its failure"
            )
            if retires { XCTAssertNil(f.session.claudeController) }
            else if let replacement {
                XCTAssertTrue(f.session.claudeController === replacement)
                let shutdowns = await replacement.shutdownCount
                XCTAssertEqual(shutdowns, 0, "Old adoption cleanup must never cancel the replacement controller")
            } else { XCTAssertNil(f.session.claudeController, "A terminal unadopted controller cannot remain selected for reuse") }
            XCTAssertNil(f.listener.pendingProviderTurnID)
            XCTAssertFalse(f.listener.isBusy)
            XCTAssertFalse(f.harness.host.test_runtimeHost.claudeCoordinator.hasPendingProviderWork(for: f.session))
            if !retires {
                let hasTurn = await f.controller.hasTurnInFlight
                XCTAssertFalse(hasTurn, "The exact unadopted controller must not strand provider work")
                XCTAssertFalse(f.session.items.contains { $0.kind == .error })
            }
            XCTAssertEqual(f.session.mcpFollowUpRunPending, !retires)
            XCTAssertEqual(
                f.session.mcpControlContext?.preparedEpoch != nil,
                retires,
                "Only the still-current retiring writer may acknowledge the accepted epoch"
            )
            let epoch = try await AgentRunSessionStore.currentEpoch(for: XCTUnwrap(f.session.mcpControlContext).registration)
            XCTAssertNotNil(epoch, "Domain acceptance is not dispatch permission")
            await cleanup(f)
        }
    }

    func testProviderAdmissionRefusalRetiresPendingPermissionsInsteadOfStrandingThem() async throws {
        for retires in [false, true] {
            let f = try await fixture(mcp: true)
            let command = try XCTUnwrap(f.harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
            if retires { command.writer.scope.beginRetirement() }
            else { f.session.recordRestorationTerminal(.loadFailed) }
            XCTAssertTrue(command.writer.isCurrent)
            XCTAssertFalse(command.isCurrent)
            try await feed(["type": "control_request", "request_id": "inadmissible-provider", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
            await until("inadmissible provider permissions are retired") { f.session.claudeController == nil }
            XCTAssertFalse(f.session.mcpFollowUpRunPending)
            XCTAssertEqual(f.session.runState, .failed)
            XCTAssertNil(f.session.activeRunOwnership)
            XCTAssertNil(f.listener.pendingProviderTurnID)
            XCTAssertFalse(f.listener.isBusy)
            let epoch = try await AgentRunSessionStore.currentEpoch(for: XCTUnwrap(f.session.mcpControlContext).registration)
            XCTAssertNil(epoch)
            await cleanup(f)
        }
    }

    func testProviderEpochKeepsControlContextAmbiguityVetoWithoutPresentation() async throws {
        let f = try await fixture(mcp: true)
        let command = try XCTUnwrap(f.harness.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
        let writer = command.writer
        let other = writer.scope.makeSession(tabID: UUID())
        other.mcpControlContext = f.session.mcpControlContext
        var sessions = writer.scope.sessions
        sessions[other.tabID] = other
        writer.scope.replaceSessions(sessions)
        XCTAssertTrue(command.isCurrent, "An unbound control-context copy is not a competing persistent writer")
        let refused = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: .init(session: f.session))
        XCTAssertFalse(refused)
        XCTAssertFalse(f.session.mcpFollowUpRunPending, "A control-context veto must not advertise an admitted follow-up")
        let registration = try XCTUnwrap(f.session.mcpControlContext).registration
        let before = await AgentRunSessionStore.currentEpoch(for: registration)
        XCTAssertNil(before)
        sessions.removeValue(forKey: other.tabID)
        writer.scope.replaceSessions(sessions)
        let attachment = writer.scope.presentation.attach(f.session, sink: .init(activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in }))
        writer.scope.presentation.detach(attachment)
        let prepared = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: .init(session: f.session))
        XCTAssertTrue(prepared, "Runtime epoch preparation does not require a presentation sink")
        XCTAssertEqual(f.session.mcpControlContext?.preparedEpoch, f.session.mcpControlContext?.currentEpoch)
        await cleanup(f)
    }

    func testInternalCancellationDuringPendingAdoptionPreservesQueuedLocalWork() async throws {
        let f = try await fixture(mcp: true)
        let gate = Gate()
        f.harness.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
        try await feed(assistant("pending provider"), f.controller)
        await until("provider epoch preparation is held") { gate.isWaiting }
        f.session.pendingInstructions.append("queued local input")
        let adoption = f.listener.adoptionTask
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID, origin: .internalLifecycle)
        gate.open()
        await adoption?.value
        XCTAssertEqual(f.session.pendingInstructions.map(\.providerText), ["queued local input"])
        XCTAssertNil(f.session.claudeController)
        XCTAssertFalse(f.listener.isBusy)
        await cleanup(f)
    }

    func testRetiredPreparationInboxCannotLoseFreshProcessAnswer() async throws {
        let replacement = MonitorFakeNativeController()
        let (h, session, _, oldListener) = try await spyFixture(replacement: replacement)
        let oldRunID = session.runID
        let reservation = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        await replacement.setImmediateReplyDuringSend(true)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "fresh replacement input",
            initialMessageForRun: "fresh replacement input", attachments: [], preparedClaudeEvents: reservation
        )
        await until("fresh process answer reaches its replacement reservation") { session.runState == .completed && session.agentTask == nil }
        XCTAssertNotEqual(session.runID, oldRunID)
        XCTAssertFalse(oldListener.isCurrent())
        XCTAssertTrue(reservation.subscription.isClosed)
        XCTAssertEqual(session.claudeController.map { ObjectIdentifier($0) }, ObjectIdentifier(replacement))
        XCTAssertTrue(session.items.contains { $0.text.contains("immediate-steer-reply") })
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testHostPreparationReservationOwnsProviderStartBeforeRunnerDispatch() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let reservation = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        var presentedDeniedApproval = false
        listener.test_onDelivery = { event in
            if case .approvalRequest = event { presentedDeniedApproval = true }
        }
        XCTAssertNil(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session), "A competing startup fails closed without replacing the inbox")
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(requestID: .claudeControl("parked-host-start"), method: "control/can_use_tool", kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool")))
        await until("host-preparation approval is parked") { listener.pendingApprovalIDs == ["parked-host-start"] }
        XCTAssertNil(session.activeRunOwnership, "Async host preparation retains admission; provider work cannot adopt over it")
        XCTAssertNil(listener.adoptionTask)
        XCTAssertTrue(listener.subscription === reservation.subscription)
        await controller.setImmediateReplyDuringSend(true)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "host start",
            initialMessageForRun: "host start", attachments: [], preparedClaudeEvents: reservation
        )
        await until("host answer completes its sole attempt") { session.runState == .completed && session.agentTask == nil }
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls, ["permission:parked-host-start:cancel", "interrupt:interrupt", "send"])
        XCTAssertFalse(presentedDeniedApproval)
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        XCTAssertNil(listener.subscription)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testApprovalSteerProtectsProviderWorkAndImmediateAnswerWaitsForHostIDRegistration() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(requestID: .claudeControl("steer-permission"), method: "control/can_use_tool", kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool")))
        await until("provider approval is visible") { session.runState == .waitingForApproval }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        try queueSteer("replacement instruction", in: session, service: h.service)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(providerID))
        let gate = Gate()
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        await controller.setSendSuspension { await gate.wait() }
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("write receipt is held after immediate reply") { gate.isWaiting }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertEqual(session.activeRunOwnership, owner, "An immediate reply cannot outrun expected-ID registration")
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.runState, .running, "The replacement must not wait on a cancelled approval")
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls, ["permission:steer-permission:cancel", "interrupt:interrupt", "send"])
        gate.open()
        await until("host result finishes the same attempt") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        if case .exact = session.terminalAnchor(for: owner) {} else { XCTFail("A real steer supplies its exact user anchor") }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testClaudeSizeFailureCommitsOneErrorAndHoldsTheFailedConversation() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let conversation = "overfull-conversation"
        session.providerSessionID = conversation
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)
        await controller.emit(.turnCompleted(turnID: providerID, status: .claudeSizeFailure(failure)))
        await until("typed size rejection settles") { session.runState == .failed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .contextExhausted)
        XCTAssertEqual(session.activeClaudeContextAutoWakeHold?.failure, failure)
        let errors = session.items.filter { $0.kind == .error }
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(try XCTUnwrap(errors.first).text.contains("Auto-wake is paused"))
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    private func reportOverflowFixtureLoad(_ used: Int, to session: AgentTabSession) {
        _ = AgentSessionUsageRuntime().ingestNonCodexUsageReport(
            promptTokens: nil, completionTokens: nil, contextUsedTokens: used,
            modelContextWindow: 100_000, session: session
        )
    }

    private func startOverflowFixtureRun(_ h: AgentSessionLinkRunnerHarness, session: AgentTabSession, execution: AgentModeRunService) async throws {
        try await h.host.test_composeRunService(execution).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session),
            initialUserMessage: "oversized input", initialMessageForRun: "oversized input", attachments: []
        )
    }

    func testOverflowOriginUsesOnlyTheExactAcceptedInputsPriorOccupancy() async throws {
        for behavior in ["exact", "unknown", "low", "fresh-low", "fresh-withdrawn", "fresh-during-write", "compact-signal", "compact-boundary", "replace-before-write", "grouped-input", "steer", "throw"] {
            let replacement = behavior == "replace-before-write" ? MonitorFakeNativeController() : nil
            let (h, session, controller, listener) = try await spyFixture(replacement: replacement)
            let conversation = try XCTUnwrap(session.providerSessionID)
            let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)
            if behavior != "unknown" { reportOverflowFixtureLoad(behavior == "low" ? 20000 : 95000, to: session) }
            if behavior == "throw" { await controller.setFailSendAfterRecord(true) }
            let installation = listener.installationWitness
            let sendGate = Gate()
            defer { sendGate.open() }
            if behavior == "fresh-during-write" { await controller.setSendSuspension { await sendGate.wait() } }
            if replacement != nil {
                let coordinator = h.host.test_runtimeHost.claudeCoordinator
                let oldSettings = try XCTUnwrap(coordinator.test_controllerLaunchSettings(for: session))
                coordinator.test_setControllerLaunchSettings(.init(
                    runtimeVariant: oldSettings.runtimeVariant, workspacePath: "/retired-claude-fixture",
                    permissionMode: oldSettings.permissionMode, allowNativeBashTool: oldSettings.allowNativeBashTool,
                    mcpStrictMode: oldSettings.mcpStrictMode
                ), for: session)
            }
            try await startOverflowFixtureRun(h, session: session, execution: h.service)
            if behavior == "fresh-during-write" {
                await until("ordinary send suspended before returning its ID") { sendGate.isWaiting }
                XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
                reportOverflowFixtureLoad(20000, to: session)
                sendGate.open()
            }
            if behavior == "throw" {
                await until("refused write settles") { session.agentTask == nil }
                XCTAssertNil(session.activeClaudeContextAutoWakeHold)
                let count = await controller.sentCount
                XCTAssertEqual(count, 1, "An attempted write that throws cannot stamp a witness")
                await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
                continue
            }
            await until("ordinary input is registered") { session.claudeExpectedTurnIDs.count == 1 }
            let input = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let attempt = try XCTUnwrap(session.activeRunAttemptID)
            XCTAssertEqual(AgentModeViewModel.observationContextLoad(for: session)?.usedTokens, behavior == "fresh-during-write" ? 20000 : nil, behavior)
            if let replacement {
                XCTAssertTrue(session.claudeController === replacement)
                let next = await h.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: session)
                XCTAssertNotNil(next)
                XCTAssertFalse(next?.hasInstallation(installation) ?? true)
            }
            switch behavior {
            case "fresh-low", "fresh-withdrawn":
                reportOverflowFixtureLoad(20000, to: session)
                XCTAssertEqual(AgentModeViewModel.observationContextLoad(for: session)?.usedTokens, 20000)
                if behavior == "fresh-withdrawn" { session.invalidateClaudeWakeUsage() }
            case "compact-signal", "compact-boundary":
                let estimator = ClaudeContextUsageEstimator(tokenEstimator: { _ in 0 }, contextUsageBuilder: { _, _ in nil })
                if behavior == "compact-signal" { estimator.ingestStatusSignal("Compacting context", session: session) }
                else { estimator.ingestSystemSignal("Context compacted", session: session) }
            case "steer":
                try queueSteer("replacement instruction", in: session, service: h.service)
                await controller.setTurnInFlight(true)
                await controller.setInterruptedTurnID(input)
                let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
                XCTAssertTrue(accepted)
                await until("replacement input accepted") { session.claudeAcceptedHostTurnIDs.count == 2 }
            default:
                break
            }
            if behavior == "grouped-input" {
                await controller.emit(.turnsCompleted(turnIDs: [input, UUID()], status: .claudeSizeFailure(failure)))
            } else {
                await (replacement ?? controller).completeLastTurn(status: .claudeSizeFailure(failure))
            }
            await until("ordinary terminal finishes") { session.agentTask == nil }
            XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .contextExhausted, behavior)
            XCTAssertNotNil(session.activeClaudeContextAutoWakeHold, behavior)
            XCTAssertEqual(session.activeClaudeContextAutoWakeHold?.recoveryOriginAttemptID, behavior == "exact" ? attempt : nil, behavior)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCapturedClaudeOverflowRunsOneNativeMaintenanceWriteOnlyAfterToolsDrain() async throws {
        try await assertCapturedOverflowRecovery(keyed: false)
    }

    func testKeyedClaudeOverflowRunsOneNativeMaintenanceWriteOnlyAfterToolsDrain() async throws {
        try await assertCapturedOverflowRecovery(keyed: true)
    }

    private func assertCapturedOverflowRecovery(keyed: Bool) async throws {
        let runID = UUID(), tabID = UUID()
        let conversation = "application-proof-session"
        let settings = ClaudeControllerLaunchSettings(
            runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
            allowNativeBashTool: nil, mcpStrictMode: nil
        )
        let adapter = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: 1, launchSettings: settings
        ) as? ClaudeCompatibleNativeSessionAdapter)
        let native = await adapter.test_processController()
        let controller = try XCTUnwrap(native)
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        let h = await AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            claudeControllerFactory: { _, _, _, _ in adapter }, initialWorkspaceTabID: tabID
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeOverflow-\(UUID())")
        try await MainActor.run {
            let manager = try XCTUnwrap(h.host.workspaceManager)
            var workspace = try XCTUnwrap(manager.activeWorkspace)
            workspace.ephemeralFlag = false
            workspace.customStoragePath = root
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace
            h.host.test_setSuppressesAgentSessionPersistence(false)
        }
        let session = try await h.makeBoundSession(agent: .claudeCode, tabID: tabID)
        let coordinator = h.host.test_runtimeHost.claudeCoordinator
        session.installRunID(runID)
        session.providerSessionID = conversation
        session.runState = .completed
        let ready = await coordinator.test_ensureClaudeNativeSession(
            session: session, intent: .reconnect(runID: runID, providerSessionID: conversation, currency: session.persistentBindingTransitionToken())
        )
        XCTAssertEqual(ready, .ready)
        let installed = await coordinator.test_installEventListener(for: session)
        let listener = try XCTUnwrap(installed)
        addTeardownBlock {
            await coordinator.shutdownClaudeSession(session)
            try? FileManager.default.removeItem(at: root)
        }
        defer { session.saveDebounceTask?.cancel() }
        var initObserved = false
        var terminalInputIDs: [UUID]?
        var terminalStatus: NativeAgentRuntimeTurnStatus?
        listener.test_onReceive = { event in
            switch event {
            case .runtimeInit: initObserved = true
            case let .turnCompleted(id, status): (terminalInputIDs, terminalStatus) = ([id], status)
            case let .turnsCompleted(ids, status): (terminalInputIDs, terminalStatus) = (ids, status)
            default: break
            }
        }
        defer { listener.test_onReceive = nil }
        try await feed([
            "type": "system", "subtype": "init", "claude_code_version": "2.1.330",
            "session_id": conversation, "capabilities": keyed ? ["msg_lifecycle_v1"] : []
        ], controller)
        await until("native init observed before seeding occupancy") { initObserved }

        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let links = h.host.test_linkExecution
        var toolsAreActive = true
        var checkedDrain = false
        links.activeMCPToolProbe = { id in
            guard id == runID else { return false }
            checkedDrain = true
            return toolsAreActive
        }
        defer { links.activeMCPToolProbe = { _ in false } }
        seedCompletedOverflowFixtureTurn(session)
        let sendGate = Gate()
        defer { sendGate.open() }
        await controller.test_setBeforeConfigurationSend { await sendGate.wait() }
        try await startOverflowFixtureRun(h, session: session, execution: service)
        await until("native send reaches the configured write boundary") { sendGate.isWaiting }
        let priorLoad = AgentModeViewModel.observationContextLoad(for: session)
        XCTAssertEqual(priorLoad?.usedTokens, 95000)
        XCTAssertEqual(priorLoad?.windowTokens, 100_000)
        XCTAssertEqual(priorLoad?.confidence, .exact)
        await controller.test_setBeforeConfigurationSend {}
        sendGate.open()
        await until("native user write is accepted") { session.claudeExpectedTurnIDs.count == 1 }
        let input = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let origin = session.activeRunAttemptID
        XCTAssertEqual(session.runID, runID)
        try await feedCapturedOverflow(to: controller, conversation: conversation, answering: keyed ? input : nil)
        await until("native rejection terminal commits") { session.agentTask == nil }
        XCTAssertEqual(terminalInputIDs, [input])
        XCTAssertEqual(terminalStatus, .claudeSizeFailure(.init(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)))
        let hold = try XCTUnwrap(session.activeClaudeContextAutoWakeHold)
        XCTAssertEqual(hold.recoveryOriginAttemptID, origin)
        guard hold.recoveryOriginAttemptID == origin else { return }
        await until("real link scheduler reaches the originating drain") { checkedDrain }
        XCTAssertEqual(session.items.count(where: { $0.kind == .error }), 1)
        XCTAssertNil(AgentModeViewModel.observationContextLoad(for: session)?.usedTokens)
        XCTAssertEqual(writes.count, 1, "No maintenance before the original tools drain")

        toolsAreActive = false
        await until("one native compact write is accepted") { writes.count == 2 && session.claudeExpectedTurnIDs.count == 1 }
        let compact = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
        let message = try XCTUnwrap(compact["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["text"] as? String }, ["/compact"])
        try await feed([
            "type": "system", "subtype": "compact_boundary", "session_id": conversation,
            "compact_metadata": ["trigger": "manual", "pre_tokens": 95000, "post_tokens": 10000]
        ], controller)
        try await feed([
            "type": "result", "subtype": "success", "session_id": conversation,
            "local_command": "compact", "queued_turn_count": 0, "is_error": false
        ], controller)
        await until("maintenance and its settlement drain") { session.agentTask == nil && !links.hasPendingSelfCompactEffects(for: session) }
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .compacted)
        XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .notSent)
        XCTAssertNil(session.activeClaudeContextAutoWakeHold)
        XCTAssertNil(AgentModeViewModel.observationContextLoad(for: session)?.usedTokens)
        XCTAssertEqual(writes.count, 2, "No rejected text replay or continuation write")

        seedCompletedOverflowFixtureTurn(session)
        try await startOverflowFixtureRun(h, session: session, execution: service)
        await until("second ordinary input accepted") { writes.count == 3 && session.claudeExpectedTurnIDs.count == 1 }
        let second = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        XCTAssertNotEqual(second, input)
        try await feedCapturedOverflow(to: controller, conversation: conversation, answering: keyed ? second : nil)
        await until("second rejection settles") { session.runState == .failed && session.agentTask == nil }
        XCTAssertNotNil(session.activeClaudeContextAutoWakeHold)
        XCTAssertNil(session.activeClaudeContextAutoWakeHold?.recoveryOriginAttemptID)
        XCTAssertFalse(links.hasPendingSelfCompactEffects(for: session))
        XCTAssertEqual(writes.count, 3, "No second compact in the same conversation")
    }

    private func seedCompletedOverflowFixtureTurn(_ session: AgentTabSession) {
        // The previous turn completed with real measured usage. Result accounting rebuilds
        // the display snapshot from those completed usage rows, not an in-progress accumulator.
        XCTAssertTrue(AgentSessionUsageRuntime().ingestNonCodexTurnFinalization(
            promptTokens: 95000, completionTokens: 120, contextUsedTokens: 95000,
            modelContextWindow: 100_000, session: session
        ))
        XCTAssertEqual(session.providerTokenUsageByTurn.last?.contextUsedTokens, 95000)
    }

    private func feedCapturedOverflow(to controller: ClaudeNativeProcessSessionController, conversation: String, answering input: UUID?) async throws {
        let repo = (0 ..< 5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let fixture = repo.appendingPathComponent("Packages/RepoPromptAgentProviders/Tests/RepoPromptClaudeCompatibleProviderTests/Fixtures/claude-cli-2.1.330-prompt-too-long.fixture.ndjson")
        let lines = try Data(contentsOf: fixture).split(separator: 10)
        XCTAssertEqual(lines.count, 2)
        for line in lines {
            var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            frame["session_id"] = conversation
            // The capture is legacy/unkeyed; adapt only identity for the keyed test transport.
            if let input, frame["type"] as? String == "result" { frame["user_message_uuid"] = input.uuidString }
            try await feed(frame, controller)
        }
    }

    func testLateApprovalCancellationDoesNotReopenWaitingStateAfterSteer() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("late-steer-permission"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is visible") { session.runState == .waitingForApproval }
        try queueSteer("replacement instruction", in: session, service: h.service)
        await controller.setInterruptedTurnID(providerID)
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("replacement send is registered") {
            !session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).isEmpty
                && session.pendingApproval == nil
        }
        XCTAssertEqual(session.runState, .running)
        var deliveredLateCancellation = false
        listener.test_onDelivery = { event in
            if case .approvalCancelled = event { deliveredLateCancellation = true }
        }
        await controller.emit(.approvalCancelled(requestID: "late-steer-permission"))
        await until("late cancellation is delivered") { deliveredLateCancellation }
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.runState, .running)
        await controller.completeLastTurn(status: .completed)
        await until("replacement completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStopRestoresHeldClaudeFilesAndTagsOnceWithoutSending() async throws {
        try await assertHeldClaudeStop(includeTaggedMessage: false)
        try await assertHeldClaudeStop(includeTaggedMessage: true)
    }

    private func assertHeldClaudeStop(includeTaggedMessage: Bool) async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: UUID()))
        await until("provider starts") { session.runState == .running }
        let image = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        let tag = AgentTaggedFileAttachment(relativePath: "Note.swift", displayName: "Note.swift")
        session.isMCPInstructionDispatchInProgress = true
        session.pendingFileAttachments = [image]
        let submitted = await h.host.submitUserTurn(text: "", tabID: session.tabID)
        XCTAssertEqual(submitted, .submitted)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.first?.attachments, [image])
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        if includeTaggedMessage { try queueSteer("tagged", in: session, service: service, tags: [tag]) }
        let expectedTags = includeTaggedMessage ? [tag] : []
        let expectedDraft = includeTaggedMessage ? "tagged\nnewer typing" : "newer typing"
        session.draftText = "newer typing"
        session.pendingFileAttachments = [newer]

        await service.cancelRun(tabID: session.tabID, session: session, intent: .userStop, completion: .terminalTeardownCompleted)
        session.isMCPInstructionDispatchInProgress = false
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertEqual(session.pendingFileAttachments, [image, newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, expectedTags)
        XCTAssertEqual(session.draftText, expectedDraft)
        session.pendingFileAttachments = [newer]
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.pendingFileAttachments, [newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, expectedTags)
        XCTAssertEqual(session.draftText, expectedDraft)
        let sends = await controller.sentCount
        XCTAssertEqual(sends, 0)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    /// The route of a live process, as the steering wait sees it: linked but not connected yet.
    @AgentSessionActor
    private final class SteerRoute {
        var isLinked = true
        var isConnected = false
        var callerIsCurrent = true
        private(set) var checks = 0

        init(host: AgentModeViewModel, tabID: UUID) throws {
            let linkExecution = host.test_linkExecution
            let endpoint = try XCTUnwrap(linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID))
            let connectionID = UUID()
            linkExecution.test_agentSessionLinkHasActiveOutboundLink = { @AgentSessionActor _ in self.isLinked }
            linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { @AgentSessionActor runID, _, _ in
                self.checks += 1
                guard self.isConnected else { return nil }
                return AgentSessionLinkRunCatalogRouteToken(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, _ in token.connectionID == connectionID }
        }
    }

    private func unroutedSteerFixture() async throws -> (
        AgentSessionLinkRunnerHarness, AgentTabSession, MonitorFakeNativeController, AgentModeRunService, SteerRoute
    ) {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        await controller.emit(.providerTurnStarted(turnID: UUID()))
        await until("the turn to steer is running") { session.runState == .running }
        return try (h, session, controller, service, SteerRoute(host: h.host, tabID: session.tabID))
    }

    func testSteersWaitForALateRouteAndGoOutOnceInOrder() async throws {
        let (h, session, controller, service, route) = try await unroutedSteerFixture()
        try queueSteer("first steer", in: session, service: service)
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("the first steer waits for its route") { route.checks >= 3 }
        try queueSteer("second steer", in: session, service: service)
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        let early = await controller.sentCount
        XCTAssertEqual(early, 0, "nothing is written without a route")

        let flush = try XCTUnwrap(session.claudeSteeringFlushTask)
        route.isConnected = true
        await flush.task.value

        let sent = await controller.sentMessages
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.first?.contains("first steer") == true)
        XCTAssertTrue(sent.last?.contains("second steer") == true)
        XCTAssertEqual(shutdowns, 0, "steering never replaces the process")
        XCTAssertFalse(session.items.contains { $0.kind == .error })
        XCTAssertEqual(session.draftText, "")
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStopEndsASteersRouteWaitAndReturnsItOnce() async throws {
        let (h, session, controller, service, route) = try await unroutedSteerFixture()
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        try queueSteer("stopped steer", in: session, service: service, files: [held])
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("the steer waits for its route") { route.checks >= 3 }
        let flush = try XCTUnwrap(session.claudeSteeringFlushTask)

        let stopped = ContinuousClock.now
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await flush.task.value
        XCTAssertLessThan(ContinuousClock.now - stopped, .seconds(5), "Stop does not sit out the 10 s wait")

        route.isConnected = true
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(session.draftText, "stopped steer")
        XCTAssertEqual(session.pendingFileAttachments, [held])
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testShutdownSavesASteerThatIsWaitingForItsRoute() async throws {
        let (h, session, controller, service, route) = try await unroutedSteerFixture()
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        try queueSteer("waiting steer", in: session, service: service, files: [held])
        try queueSteer("next steer", in: session, service: service)
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("the steer waits for its route") { route.checks >= 3 }
        let flush = try XCTUnwrap(session.claudeSteeringFlushTask)

        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        await flush.task.value

        XCTAssertEqual(session.composerState.recoveredQueue, [
            .init(text: "waiting steer", attachments: [held], tags: [], workflow: nil),
            .init(text: "next steer", tags: [], workflow: nil)
        ])
        XCTAssertEqual(session.draftText, "", "it is saved in one place only")
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 0)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testProcessExitReturnsAWaitingSteerOnceWithItsFiles() async throws {
        for cooperative in [false, true] {
            let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: cooperative)
            let route = try SteerRoute(host: h.host, tabID: session.tabID)
            try await assertProcessExitReturnsAWaitingSteer(h, session, controller, route)
        }
        // A turn the process began by itself ends on a path that also retires its controller.
        let (h, session, controller, _, route) = try await unroutedSteerFixture()
        try await assertProcessExitReturnsAWaitingSteer(h, session, controller, route)
    }

    private func assertProcessExitReturnsAWaitingSteer(
        _ h: AgentSessionLinkRunnerHarness, _ session: AgentTabSession,
        _ controller: MonitorFakeNativeController, _ route: SteerRoute
    ) async throws {
        let turnID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let sentBefore = await controller.sentCount
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        XCTAssertTrue(queueProductionClaudeSteer("waiting steer", in: session, harness: h, files: [held]))
        await until("the steer waits for its route") { route.checks >= 3 }
        let flush = try XCTUnwrap(session.claudeSteeringFlushTask)
        session.draftText = "newer typing"

        // What a dead process reports: the error, its failed turn, then the end of its events.
        await controller.exitProcess()
        await controller.emit(.error("Claude process exited unexpectedly."))
        await controller.emit(.turnCompleted(turnID: turnID, status: .failed))
        await controller.shutdown()
        await until("the run fails") { session.runState == .failed && session.agentTask == nil }
        await flush.task.value

        XCTAssertEqual(session.draftText, "waiting steer\nnewer typing")
        XCTAssertEqual(session.pendingFileAttachments, [held])
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty, "the next start has nothing left to send")
        XCTAssertNil(session.claudeSteeringFlushTask)
        let sentAfter = await controller.sentCount
        XCTAssertEqual(sentAfter, sentBefore)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testSteerWhoseRouteNeverArrivesIsReturnedOnceWithItsFiles() async throws {
        let (h, session, controller, service, route) = try await unroutedSteerFixture()
        h.host.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(perWaitSeconds: 0.3, totalSeconds: 0.3)
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        try queueSteer("unrouted steer", in: session, service: service, files: [held])
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("the steer waits for its route") { route.checks >= 3 }
        session.draftText = "newer draft"
        session.pendingFileAttachments = [newer]
        await session.claudeSteeringFlushTask?.task.value

        let sent = await controller.sentCount
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(shutdowns, 0, "steering never replaces the process")
        XCTAssertEqual(session.draftText, "unrouted steer\nnewer draft", "text and files come back together")
        XCTAssertEqual(session.pendingFileAttachments, [held, newer])
        XCTAssertEqual(session.items.count { $0.kind == .error && $0.text.contains("[route:unavailable]") }, 1)
        XCTAssertEqual(session.runState, .running, "the turn being steered carries on")
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testRouteWaitEndsEarlyWhenTheLinkOrItsCallerIsGone() async throws {
        let (h, session, _, service, route) = try await unroutedSteerFixture()
        let started = ContinuousClock.now
        let unlinked = Task {
            await h.host.test_linkExecution.qualifyProviderInputRoute(
                for: session, routeWait: .init(timeout: 30, isSteering: true, isCurrent: { true })
            )
        }
        await until("the wait starts") { route.checks >= 3 }
        route.isLinked = false
        let withoutLink = await unlinked.value
        XCTAssertEqual(withoutLink, .notRequired, "a session with no link left needs no route")

        route.isLinked = true
        let checks = route.checks
        let finished = Task {
            await h.host.test_linkExecution.qualifyProviderInputRoute(
                for: session, routeWait: .init(timeout: 30, isSteering: true, isCurrent: { route.callerIsCurrent })
            )
        }
        await until("the second wait starts") { route.checks >= checks + 3 }
        route.callerIsCurrent = false
        let withoutCaller = await finished.value
        XCTAssertEqual(withoutCaller, .superseded)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "neither wait runs to its limit")
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testDefinitivelyUnsentSteerReleasesCompletedProviderWork() async throws {
        try await assertUnsentSteerRecovery(superseded: false, heldWhileQueued: true)
        try await assertUnsentSteerRecovery(superseded: false, heldWhileQueued: false)
    }

    func testSupersededSteerRestoresDequeuedFileAndDraftExactlyOnce() async throws {
        try await assertUnsentSteerRecovery(superseded: true, heldWhileQueued: true)
        try await assertUnsentSteerRecovery(superseded: true, heldWhileQueued: false)
    }

    /// The answer finishes while the steer waits for its route in the queue, or later at its send.
    private func assertUnsentSteerRecovery(superseded: Bool, heldWhileQueued: Bool) async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let gate = Gate()
        // Refuse the real coordinator's route gate, before its physical input boundary.
        h.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, routeWait in
                // Only the queued step may wait for a route.
                let isQueued = routeWait != nil
                if isQueued == heldWhileQueued { await gate.wait() }
                if isQueued, !heldWhileQueued { return .notRequired }
                return superseded ? .superseded : .unavailable
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.test_runtimeHost.providerBindingService)
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        try queueSteer("never sent", in: session, service: service, files: [held])
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("route qualification is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("protected answer is consumed") { session.claudeExpectedTurnIDs.isEmpty }
        XCTAssertEqual(session.runState, .running)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.map(\.draftText), heldWhileQueued ? ["never sent"] : [])
        session.draftText = "new typing"
        session.pendingFileAttachments = [newer]
        gate.open()
        await until("definite refusal releases retained answer") { session.runState == .completed && session.agentTask == nil }
        let count = await controller.sentCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(session.pendingFileAttachments, [held, newer])
        XCTAssertEqual(session.draftText, "never sent\nnew typing")
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testNoWriteSteerReleasesChainedProviderWorkWithoutHidingHostFailure() async throws {
        for secondCompletesBeforeRefusal in [true, false] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let firstProviderID = UUID()
            let secondProviderID = UUID()
            await controller.emit(.providerTurnStarted(turnID: firstProviderID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .failed))
            await until("failed host answer is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            let gate = Gate()
            h.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
                isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
                qualifyAgentSessionLinkProviderInputRoute: { _, _ in await gate.wait()
                    return .unavailable
                },
                hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
                decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
            ), providerBindingService: h.host.test_runtimeHost.providerBindingService)
            try queueSteer("never sent", in: session, service: h.service)
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("route qualification is held") { gate.isWaiting }
            await controller.emit(.providerTurnStarted(turnID: secondProviderID))
            await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
            await until("first provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
            if secondCompletesBeforeRefusal {
                await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
                await until("second provider result is consumed") { !session.claudeExpectedTurnIDs.contains(secondProviderID) }
            }
            gate.open()
            if !secondCompletesBeforeRefusal {
                await until("definite refusal releases second provider") {
                    !session.claudeSupersedingProtectedTurnIDs.contains(secondProviderID)
                        && session.claudeSteeringFlushTask == nil
                }
                await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
            }
            await until("host failure remains authoritative") { session.runState == .failed && session.agentTask == nil }
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Only the original host input reached the controller")
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testTypedZeroWriteSteerRefusalReleasesCompletedProviderWork() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let gate = Gate()
        await controller.setRejectBeforeWrite(true)
        await controller.setSendSuspension { await gate.wait() }
        try queueSteer("never written", in: session, service: h.service)
        _ = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("controller validation is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        gate.open()
        await until("typed zero-write refusal releases provider success") { session.runState == .completed && session.agentTask == nil }
        let count = await controller.sentCount
        XCTAssertEqual(count, 0)
        XCTAssertNotNil(session.claudeController)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStopWithdrawsProviderApprovalParkedInHostPreparationReservation() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(write: { writes.append($0) })
        let reservation = try XCTUnwrap(f.harness.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: f.session))
        try await feed(["type": "control_request", "request_id": "parked-permission", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("unowned provider work and its approval reach the reserved inbox") {
            f.session.mcpFollowUpRunPending && f.listener.pendingApprovalIDs.count == 1
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertTrue(f.harness.host.test_runtimeHost.claudeCoordinator.hasPendingProviderAdoption(for: f.session))
        let receipt = try XCTUnwrap(f.listener.pendingApprovalIDs.first)
        XCTAssertNotNil(UUID(uuidString: receipt))
        XCTAssertNotEqual(receipt, "parked-permission", "The reserved inbox retains opaque response authority, not a wire ID")
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        await until("parked approval is denied") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "parked-permission")
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "deny")
        XCTAssertEqual(decision["interrupt"] as? Bool, true)
        XCTAssertFalse(f.listener.isBusy)
        XCTAssertNil(f.session.claudeController)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertTrue(reservation.subscription.isClosed)
        await cleanup(f)
    }

    func testPendingProviderCancellationWaitsForWithdrawnControllerTeardown() async throws {
        for (hasSettledPredecessor, explicitStop) in [(false, false), (true, false), (false, true), (true, true)] {
            let (h, session, controller, listener) = try await spyFixture()
            if hasSettledPredecessor {
                let predecessorID = UUID()
                await controller.emit(.providerTurnStarted(turnID: predecessorID))
                await until("predecessor starts") { session.activeRunOwnership != nil }
                await controller.emit(.turnsCompleted(turnIDs: [predecessorID], status: .completed))
                await until("predecessor settles") {
                    session.runState == .completed && !session.runLifecycle.terminalCommitInProgress && session.activeRunOwnership == nil
                }
                XCTAssertNotNil(session.lastTerminalCommitRevision)
            } else {
                XCTAssertNil(session.lastTerminalCommitRevision)
            }
            let reservation = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session))
            let providerID = UUID()
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.approvalRequest(.init(
                requestID: .claudeControl("parked-teardown-approval"), method: "control/can_use_tool",
                kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
            )))
            await until("provider approval is parked in host preparation") {
                listener.pendingApprovalIDs == ["parked-teardown-approval"] && listener.isBusy
            }
            XCTAssertTrue(listener.subscription === reservation.subscription)
            XCTAssertNil(session.activeRunOwnership)
            let predecessorOwnership = session.lastTerminalCommitRevision?.ownership
            let shutdownGate = Gate()
            await controller.setShutdownSuspension { await shutdownGate.wait() }
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            // A retained settled Oracle drain must not bypass pending provider-adoption teardown.
            if explicitStop { session.oracleBackgroundDrain = Task {} }
            var returned = false
            let cancellation = Task {
                await service.cancelRun(
                    tabID: session.tabID, session: session, intent: explicitStop ? .userStop : .runtimeShutdown,
                    completion: .terminalTeardownCompleted, origin: explicitStop ? .explicitStop : .internalLifecycle
                )
                returned = true
            }
            await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
            XCTAssertNil(session.claudeController)
            XCTAssertNil(session.activeRunOwnership, "Withdrawal must not invent a provider attempt")
            XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, predecessorOwnership)
            XCTAssertFalse(returned, "Teardown-completed cancellation must join this provider, not just the predecessor")
            let shutdownsBeforeRelease = await controller.shutdownCount
            XCTAssertEqual(shutdownsBeforeRelease, 0)
            let calls = await controller.inputBoundaryCalls
            XCTAssertTrue(calls.contains("permission:parked-teardown-approval:cancel"))
            shutdownGate.open()
            await cancellation.value
            XCTAssertTrue(returned)
            let shutdownsAfterRelease = await controller.shutdownCount
            XCTAssertEqual(shutdownsAfterRelease, 1)
            XCTAssertTrue(reservation.subscription.isClosed)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testRevisionlessSecondCancellationJoinsWithdrawnProviderWithoutSyntheticAttempt() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        XCTAssertNil(session.lastTerminalCommitRevision)
        let reservation = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("revisionless-teardown-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is parked in host preparation") {
            listener.pendingApprovalIDs == ["revisionless-teardown-approval"] && listener.isBusy
        }
        let shutdownGate = Gate()
        await controller.setShutdownSuspension { await shutdownGate.wait() }
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })

        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown,
            completion: .terminalPublished
        )
        await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.lastTerminalCommitRevision)
        XCTAssertTrue(reservation.subscription.isClosed)

        var returned = false
        let teardown = Task {
            await service.cancelRun(
                tabID: session.tabID, session: session, intent: .runtimeShutdown,
                completion: .terminalTeardownCompleted
            )
            returned = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "The second cancellation must join the held withdrawn provider")
        XCTAssertNil(session.activeRunOwnership, "No attempt should be active while retirement is held")
        XCTAssertNil(session.lastTerminalCommitRevision, "The second cancellation must not commit a synthetic attempt")

        shutdownGate.open()
        await teardown.value
        XCTAssertTrue(returned)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.lastTerminalCommitRevision, "The second cancellation must not commit after retirement")
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, 1)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testSecondCancellationJoinsPreviouslyWithdrawnPendingProviderShutdown() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let predecessorID = UUID()
        await controller.emit(.providerTurnStarted(turnID: predecessorID))
        await until("predecessor starts") { session.activeRunOwnership != nil }
        await controller.emit(.turnsCompleted(turnIDs: [predecessorID], status: .completed))
        await until("predecessor settles") {
            session.runState == .completed && !session.runLifecycle.terminalCommitInProgress && session.activeRunOwnership == nil
        }
        let predecessorOwnership = try XCTUnwrap(session.lastTerminalCommitRevision?.ownership)
        let reservation = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("repeated-teardown-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is parked in host preparation") {
            listener.pendingApprovalIDs == ["repeated-teardown-approval"] && listener.isBusy
        }
        let shutdownGate = Gate()
        await controller.setShutdownSuspension { await shutdownGate.wait() }
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })

        // Publication-only cancellation withdraws the provider and detaches its listener
        // without waiting for retirement.
        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown,
            completion: .terminalPublished
        )
        await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
        XCTAssertFalse(h.host.test_runtimeHost.claudeCoordinator.hasPendingProviderAdoption(for: session))

        var returned = false
        let teardown = Task {
            await service.cancelRun(
                tabID: session.tabID, session: session, intent: .runtimeShutdown,
                completion: .terminalTeardownCompleted
            )
            returned = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "A later teardown-completed cancellation must still join the withdrawn provider")
        let shutdownsBeforeRelease = await controller.shutdownCount
        XCTAssertEqual(shutdownsBeforeRelease, 0)
        XCTAssertNil(session.activeRunOwnership, "Withdrawal must not invent a provider attempt")
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, predecessorOwnership)
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls.count(where: { $0 == "permission:repeated-teardown-approval:cancel" }), 1)

        shutdownGate.open()
        await teardown.value
        XCTAssertTrue(returned)
        let shutdownsAfterRelease = await controller.shutdownCount
        XCTAssertEqual(shutdownsAfterRelease, 1)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testReplacementTransportReopensTheExistingAttemptInboxAfterEOF() async throws {
        let f = try await fixture()
        let inbox = try XCTUnwrap(f.listener.reserve())
        inbox.finish()
        f.listener.detachTransport()
        await f.controller.resetEventsStreamForNewRun()
        _ = await f.harness.host.test_runtimeHost.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(f.listener.subscription === inbox)
        var returned = false
        let waiter = Task {
            let event = await inbox.next()
            returned = true
            return event
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "An old transport EOF must not end the replacement reservation")
        inbox.append(.settlementRecheck)
        let event = await waiter.value
        if case .settlementRecheck = event {} else { XCTFail("Replacement event must reach the retained reservation") }
        f.listener.close(inbox, returningTail: false)
        await cleanup(f)
    }

    func testSentFileSteerIsRetainedWithItsTurn() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeSteerFiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await MainActor.run {
            h.host.sessionAttachmentsRootOverride = { root }
        }
        await h.host.test_syncWorkspaceInputsToRuntime()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }

        let location = await h.host.attachmentLocation(for: session)
        let directory = try XCTUnwrap(location).workspaceDirectory
        let managedRoot = AgentAttachmentStore.managedStorageRootURL(for: directory)
        try FileManager.default.createDirectory(at: managedRoot, withIntermediateDirectories: true)
        let url = managedRoot.appendingPathComponent("\(UUID().uuidString).png")
        try Data("steered image".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = AgentFileAttachment(source: .localFile(path: url.path))
        try queueSteer("use this", in: session, service: service, files: [file])
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("the running turn owns the file") { session.attachmentsPendingProviderConsumptionCleanup == [file] }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await controller.completeLastTurn(status: .completed)
        await until("the steered turn completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_attachments.waitForRetention()
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        let kept = AgentSessionAttachmentStore(rootURL: root).sessionFolderURL(sessionID: sessionID)
            .appendingPathComponent("\(file.id.uuidString).png").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: kept)), Data("steered image".utf8))
        XCTAssertEqual(session.items.first { $0.text == "use this" }?.attachments.first?.source, .localFile(path: kept))
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testUncertainSteerWriteCannotReplayProtectedProviderSuccess() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let image = AgentFileAttachment(source: .url("https://example.invalid/attempted.png"))
        try queueSteer("replacement instruction", in: session, service: service, files: [image])
        let gate = Gate()
        await controller.setFailSendAfterRecord(true)
        await controller.setSendSuspension { await gate.wait() }
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("physical write receipt is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        XCTAssertEqual(session.activeRunOwnership, owner)
        session.draftText = "newer user edit"
        gate.open()
        await until("uncertain write fails and retires instead of replaying success") { session.runState == .failed && session.claudeController == nil && session.agentTask == nil }
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertEqual(session.draftText, "newer user edit")
        XCTAssertTrue(session.items.contains { $0.text == "replacement instruction" && $0.attachments == [image] })
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        try await AsyncTestWait.waitUntil("retired controller cleanup finishes", timeout: 2) { await controller.shutdownCount == 1 }
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
    }

    /// The provider may have the first message. The one still waiting is certainly unsent.
    func testProviderFailureReportsOnlyTheMessageItWasNeverGiven() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: UUID()))
        await until("provider starts") { session.runState == .running }
        try queueSteer("attempted", in: session, service: service)
        let gate = Gate()
        await controller.setFailSendAfterRecord(true)
        await controller.setSendSuspension { await gate.wait() }
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("the first write is held") { gate.isWaiting }
        try queueSteer("waiting", in: session, service: service)
        let waiting = try XCTUnwrap(session.items.last?.id)
        let taken = TakenBackMessages()
        defer { taken.stop() }
        gate.open()
        await until("the run fails") { session.runState == .failed && session.agentTask == nil }
        XCTAssertEqual(taken.itemIDs, [waiting])
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["attempted"])
    }

    private func seedHydratedHistory(_ history: AgentTranscript, harness: AgentSessionLinkRunnerHarness, session: AgentTabSession, pendingUser: AgentChatItem? = nil) {
        // Mirror preparePersistedHydration's structured branch and hydrateSession: normalize
        // frozen caps, derive canonical working rows, install cold presentation and cursor.
        var saved = history
        if let pendingUser {
            saved.turns += AgentTranscriptIO.buildTranscript(from: [pendingUser], terminalState: .running, nextSequenceIndex: pendingUser.sequenceIndex + 1, policy: .liveSession(hidePendingQuestionToolCall: false)).turns
            saved.nextSequenceIndex = pendingUser.sequenceIndex + 1
            saved = AgentTranscriptCompactor.compact(saved, mode: .preserveDurableFrontier)
        }
        let transcript = AgentTranscriptProjectionBuilder.normalizedFrozenDetailedToolTailLimits(in: saved)
        let canonicalItems = AgentTranscriptIO.workingSourceItems(from: transcript)
        session.setItemsSilently(canonicalItems, reason: .persistedSessionHydration)
        AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(transcript, sourceItems: canonicalItems, to: session, isColdLoad: true)
        session.nextSequenceIndex = transcript.nextSequenceIndex
        session.hasSentFirstMessage = transcript.turns.contains { $0.request != nil }
        XCTAssertEqual(session.transcript, transcript)
    }

    /// The large-transcript settlement predicate's inputs, captured together so a failed wait reports every value.
    private struct LargeTranscriptSettlement: CustomStringConvertible {
        let preparationCount: Int
        let uniqueDeliveries: Int
        let runState: AgentSessionRunState
        let terminalCommitInProgress: Bool
        let listenerBusy: Bool

        var isSettled: Bool {
            preparationCount == 2 && uniqueDeliveries == 1996 && runState == .completed && !terminalCommitInProgress && !listenerBusy
        }

        var description: String {
            "settled=\(isSettled) preparationCount=\(preparationCount) uniqueDeliveries=\(uniqueDeliveries) runState=\(runState.rawValue) terminalCommitInProgress=\(terminalCommitInProgress) listenerBusy=\(listenerBusy)"
        }
    }

    func testLargeSavedTranscriptDoesNotMultiplyLiveRoutingWork() async throws {
        // Seed the retention tiers left by live compaction, then let the real compactor
        // trim and normalize once. Replaying every intermediate compaction is quadratic.
        let setupStarted = ContinuousClock.now
        var history = AgentTranscript.empty
        for index in stride(from: 0, to: 20000, by: 2) {
            history.turns += AgentTranscriptIO.buildTranscript(
                from: [.user("saved-user-\(index)", sequenceIndex: index), .assistant("saved-answer-\(index + 1)", sequenceIndex: index + 1)],
                terminalState: .completed, nextSequenceIndex: index + 2,
                policy: .liveSession(hidePendingQuestionToolCall: false)
            ).turns
            history.nextSequenceIndex = index + 2
        }
        // Keep 34 summary turns plus the final full turn, matching the measured live
        // fixture's 9,999 frozen turns, 2 working rows, and 70 working units.
        for index in history.turns.indices.dropLast() {
            history.turns[index].retentionTier = index < 9965 ? .archived : .summary
        }
        history = AgentTranscriptCompactor.compact(history, mode: .recomputeAll)
        XCTAssertEqual(history.nextSequenceIndex, 20000)
        XCTAssertEqual(history.turns.count, 10000)
        XCTAssertEqual(AgentTranscriptIO.workingSourceItems(from: history).count, 2)
        XCTAssertEqual(history.compactionFrontier?.frozenPrefixTurnCount, 9999)
        XCTAssertEqual(AgentTranscriptCompactor.estimatedWorkingUnitCount(for: history), 70)
        print("C2 compacted setup=\(setupStarted.duration(to: .now)) seededItems=20000 turns=\(history.turns.count) workingRows=\(AgentTranscriptIO.workingSourceItems(from: history).count) frozenPrefix=\(history.compactionFrontier?.frozenPrefixTurnCount ?? 0) workingUnits=\(AgentTranscriptCompactor.estimatedWorkingUnitCount(for: history))")
        AgentTranscriptDebugInstrumentation.configure(.init(refreshAttemptHandler: { metrics in
            print("C2 refresh tab=\(metrics.tabID) state=\(metrics.runState) path=\(metrics.incrementalPath)")
        }))
        defer { AgentTranscriptDebugInstrumentation.reset() }
        var counts: [Int] = []
        for seedCount in [0, 20000] {
            let setupStarted = ContinuousClock.now
            print("C2 routing fixture begin seed=\(seedCount)")
            let f = try await fixture(mcp: true)
            await MainActor.run {
                f.harness.host.test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(true)
            }
            seedHydratedHistory(seedCount == 0 ? .empty : history, harness: f.harness, session: f.session)
            let baseline = f.session.transcriptPerformanceSnapshot
            var terminalStarted: ContinuousClock.Instant?
            var terminalDurations: [Duration] = []
            print("C2 routing fixture ready seed=\(seedCount) setup=\(setupStarted.duration(to: .now))")
            var resume: CheckedContinuation<Void, Never>?
            var preparationCount = 0
            f.harness.host.test_mcp.test_afterEpochBegan = {
                preparationCount += 1
                if preparationCount == 2, let terminalStarted { terminalDurations.append(terminalStarted.duration(to: .now)) }
                if preparationCount == 1 { await withCheckedContinuation { resume = $0 } }
            }
            var receivedCompletions = 0
            f.listener.test_onReceive = { event in
                if case .turnsCompleted = event { receivedCompletions += 1 }
            }
            var deliveries: [String: Int] = [:]
            f.listener.test_onDelivery = { event in
                if case .turnsCompleted = event {
                    terminalStarted = .now
                }
                if case let .stream(value) = event, value.type == "task_progress", let text = value.text {
                    deliveries[text, default: 0] += 1
                }
            }
            var frames: [[String: Any]] = []
            for i in 0 ..< 998 {
                frames.append(["type": "system", "subtype": "task_progress", "description": "progress-\(i)"])
            }
            frames += [result("first-terminal"), assistant("second-live")]
            for i in 998 ..< 1996 {
                frames.append(["type": "system", "subtype": "task_progress", "description": "progress-\(i)"])
            }
            frames.append(result("second-terminal"))
            XCTAssertEqual(frames.count + 1, 2000)
            var bytes = Data()
            for frame in frames {
                try bytes.append(JSONSerialization.data(withJSONObject: frame))
                bytes.append(10)
            }
            let started = ContinuousClock.now
            try await feed(assistant("first-live"), f.controller)
            await until("hold the adoption gap", timeout: .seconds(120)) { resume != nil }
            let busy = !f.harness.host.test_runtimeScope.settlement(for: f.session).canJoinHostDrain
            XCTAssertTrue(busy)
            await f.controller.test_handleConfigurationStdoutChunk(bytes)
            await until("the whole burst is parked", timeout: .seconds(120)) { receivedCompletions == 2 }
            XCTAssertGreaterThan(f.listener.test_handoffCount, 1996, "One input burst is retained losslessly, not count-capped")
            resume?.resume()
            resume = nil
            func settlement() -> LargeTranscriptSettlement {
                LargeTranscriptSettlement(
                    preparationCount: preparationCount,
                    uniqueDeliveries: deliveries.count,
                    runState: f.session.runState,
                    terminalCommitInProgress: f.session.runLifecycle.terminalCommitInProgress,
                    listenerBusy: f.listener.isBusy
                )
            }
            // A generous watchdog detects hangs without treating CI performance as a correctness requirement.
            await until("both bursts settle", timeout: .seconds(120)) { settlement().isSettled }
            let elapsed = started.duration(to: .now)
            // No suspension separates this from the wait's final evaluation, so these are the values it judged.
            let settlementAtDeadline = settlement()
            print("C2 settlement seed=\(seedCount) phase=deadline elapsed=\(elapsed) \(settlementAtDeadline)")
            try terminalDurations.append(XCTUnwrap(terminalStarted).duration(to: .now))
            XCTAssertEqual(terminalDurations.count, 2)
            XCTAssertEqual(deliveries.count, 1996)
            XCTAssertTrue(deliveries.values.allSatisfy { $0 == 1 })
            counts.append(deliveries.values.reduce(0, +))
            XCTAssertNil(f.listener.subscription)
            XCTAssertEqual(f.listener.test_handoffCount, 0)
            XCTAssertFalse(f.listener.isBusy)
            let metrics = f.session.transcriptPerformanceSnapshot
            print("C2 routing seed=\(seedCount) frames=2000 deliveredProgress=\(counts.last!) elapsed=\(elapsed) terminals=\(terminalDurations) incrementalAttempts=\(metrics.incrementalImportAttemptCount - baseline.incrementalImportAttemptCount) successes=\(metrics.incrementalImportSuccessCount - baseline.incrementalImportSuccessCount) fallbacks=\(metrics.incrementalImportFallbackCount - baseline.incrementalImportFallbackCount) importMS=\(String(describing: metrics.lastImportDurationMS))")
            print("C2 refresh cost seed=\(seedCount) requests=\(metrics.refreshRequestCount - baseline.refreshRequestCount) immediate=\(metrics.refreshImmediateCount - baseline.refreshImmediateCount) coalesced=\(metrics.refreshCoalescedCount - baseline.refreshCoalescedCount) lastTotalMS=\(String(describing: metrics.lastRefreshTotalDurationMS)) maxTotalMS=\(String(describing: metrics.maxRefreshTotalDurationMS))")
            await cleanup(f)
        }
        XCTAssertEqual(counts, [1996, 1996])
    }

    func testAdoptedTurnsKeepRealMCPRouteUntilStopAndLateCleanupCannotRevokeSuccessor() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let manager = ServerNetworkManager.shared
            let (window, windowID, vm, catalogService) = await MainActor.run {
                let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                WindowStatesManager.shared.registerWindowState(window)
                return (window, window.windowID, window.agentModeViewModel, window.mcpServer.windowMCPToolCatalogService)
            }
            let registration = try await AppDomainRuntimeComposition.shared.register(catalogService)
            var connections: [PersistentMCPTestEndpoint] = []
            var policies: [MCPRunRoutingCleanupReceipt] = []
            var fixtureWorkspace: WorkspaceModel?
            var session: AgentTabSession?
            var storeRegistration: AgentRunSessionStore.Registration?
            let authority = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: windowID)
            let cleanup: @AgentSessionActor () async -> Void = {
                if let session { await vm.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session) }
                if let storeRegistration { await AgentRunSessionStore.cleanup(registration: storeRegistration) }
                for connection in connections {
                    connection.client.close()
                    await connection.connectionManager.stop()
                    await manager.debugRemoveConnection(connection.connectionID)
                }
                for policy in policies {
                    await manager.cleanupRunRoutingState(ownedBy: policy)
                }
                await vm.test_retireAndCancelFixture()
                await window.tearDown()
                if let fixtureWorkspace {
                    let deleted = await authority.delete(workspaceID: fixtureWorkspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied)
                    let directory = await MainActor.run {
                        window.workspaceManager.workspaceFileURL(for: fixtureWorkspace).deletingLastPathComponent()
                    }
                    if FileManager.default.fileExists(atPath: directory.path) {
                        do { try FileManager.default.removeItem(at: directory) }
                        catch { XCTFail("Remove Claude route fixture storage: \(error)") }
                    }
                }
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                await MainActor.run {
                    WindowStatesManager.shared.unregisterWindowState(window)
                }
            }
            do {
                let workspaceManager = await MainActor.run { window.workspaceManager }
                await workspaceManager.awaitInitialized()
                let tabID = UUID(), sessionID = UUID()
                let workspace: WorkspaceModel = {
                    var model = WorkspaceModel(name: "Claude adopted route fixture", repoPaths: [])
                    model.composeTabs = [ComposeTabState(id: tabID, name: "Claude route", activeAgentSessionID: sessionID)]
                    model.activeComposeTabID = tabID
                    return model
                }()
                let workspaceFileURL = await MainActor.run { workspaceManager.workspaceFileURL(for: workspace) }
                let created = try await authority.create(workspace, fileURL: workspaceFileURL)
                _ = try XCTUnwrap(created.disposition == .applied ? created : nil)
                fixtureWorkspace = workspace
                let persisted = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "Claude route", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                let maybeProjection = await MainActor.run { window.domainWorkspacePresentationBridgeForTesting }
                let projection = try XCTUnwrap(maybeProjection)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                let switched = await workspaceManager.switchWorkspace(to: workspace, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                let host = try XCTUnwrap(adopted ? vm.test_runtimeHost : nil)
                XCTAssertNotEqual(host.routeID, windowID)
                await MainActor.run {
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                }
                let live = await vm.ensureSessionReady(tabID: tabID, reconnectActiveProviders: false)
                session = live
                let registered = await AgentRunSessionStore.register(sessionID: sessionID)
                storeRegistration = registered
                live.mcpControlContext = try .init(sessionID: sessionID, activationID: UUID(), writerIdentity: controlWriterIdentity(for: live), registration: registered, currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil)
                let controller = MonitorFakeNativeController()
                let runID = UUID()
                live.installRunID(runID)
                live.claudeController = controller
                let originalListener = await vm.test_runtimeHost.claudeCoordinator.test_installEventListener(for: live)
                @AgentSessionActor func connect(_ runID: UUID) async throws -> (PersistentMCPTestEndpoint, MCPRunRoutingCleanupReceipt) {
                    let policy = await manager.installClientConnectionPolicy(
                        for: AgentProviderKind.claudeMCPClientID, windowID: host.routeID,
                        restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                        reason: "Claude adoption route regression", ttl: 60, tabID: tabID, runID: runID,
                        additionalTools: [MCPWindowToolName.getFileTree], purpose: .agentModeRun, taskLabelKind: .pair,
                        allowsAgentExternalControlTools: false, routingOwner: host.route,
                        originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(policy)
                    policies.append(receipt)
                    await manager.setEnabled(true)
                    let endpoint = try await PersistentMCPTestEndpoint.make(label: "claude-adoption-route", networkManager: manager, clientName: AgentProviderKind.claudeMCPClientID, requiredToolNames: [MCPWindowToolName.getFileTree])
                    connections.append(endpoint)
                    return (endpoint, receipt)
                }
                @AgentSessionActor func callTree(_ connection: PersistentMCPTestEndpoint, runID: UUID) async throws {
                    let response = try await connection.callTool(name: MCPWindowToolName.getFileTree, arguments: ["type": "roots"], timeoutSeconds: 3)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                    XCTAssertNil(object["error"])
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true)
                    let routed = await manager.debugCachedRunID(for: connection.connectionID)
                    XCTAssertEqual(routed, runID)
                    XCTAssertEqual(host.route.runRouteBindings.connectionID(forRunID: runID), connection.connectionID)
                }
                // The process connection is initially admitted during a scheduled attempt. Its
                // committed read route survives returning the controller to the idle listener.
                let initial = live.beginRunAttempt(source: "Claude scheduled process connection")
                let (connection, originalPolicy) = try await connect(runID)
                try XCTUnwrap(originalListener).routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([originalPolicy])
                XCTAssertTrue(live.endRunAttempt(ifCurrent: initial, source: "Claude process now idle"))
                var epochs: [AgentRunTurnEpoch] = []
                for index in 0 ..< 2 {
                    let turnID = UUID()
                    await controller.emit(.providerTurnStarted(turnID: turnID))
                    await until("real-route provider turn adopts") { live.runState == .running }
                    try epochs.append(XCTUnwrap(live.activeRunOwnership?.turnEpoch))
                    XCTAssertEqual(live.runID, runID)
                    try await callTree(connection, runID: runID)
                    await controller.emit(.stream(.init(type: "content", text: "route answer \(index)")))
                    await controller.emit(.turnsCompleted(turnIDs: [turnID], status: .completed))
                    await until("real-route terminal publishes") { live.runState == .completed && !live.runLifecycle.terminalCommitInProgress }
                    XCTAssertEqual(host.route.runRouteBindings.connectionID(forRunID: runID), connection.connectionID)
                }
                XCTAssertNotEqual(epochs[0], epochs[1])
                let preparation = Gate()
                vm.test_mcp.test_afterEpochBegan = { await preparation.wait() }
                defer { preparation.open()
                    vm.test_mcp.test_afterEpochBegan = nil
                }
                let installedListener = await vm.test_runtimeHost.claudeCoordinator.test_installEventListener(for: live)
                let listener = try XCTUnwrap(installedListener)
                await controller.emit(.providerTurnStarted(turnID: UUID()))
                await until("third turn waits in fresh epoch preparation") { preparation.isWaiting }
                XCTAssertEqual(vm.test_mcp.mcpSnapshot(for: live)?.status, .running)
                let adoption = listener.adoptionTask
                let execution = try XCTUnwrap(host.scope.linkExecution)
                let endpoint = try XCTUnwrap(execution.agentSessionLinkObserverEndpoint(tabID: tabID))
                let candidate = try XCTUnwrap(execution.agentSessionLinkRuntimeCandidate(for: endpoint, displayName: "Claude route"))
                let observer = DomainAgentSessionLinkEndpointIdentity(windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1)
                let stop = await execution.agentSessionLinkPerformStop(
                    to: candidate,
                    request: .init(requestID: UUID(), linkID: UUID(), linkGeneration: 1, observerEndpoint: observer, observerDisplayName: "Overseer"),
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    queueHasCommittedDrain: { false }, withdrawInbound: { true }, commitAuthorization: { .committed }
                )
                if case let .settled(receipt) = stop {
                    XCTAssertEqual(receipt.result, .stopped)
                    XCTAssertEqual(receipt.stopRequested, true)
                    XCTAssertEqual(receipt.resultingRunState, "pending_start_withdrawn")
                } else { XCTFail("Pending adoption must produce an attributed managed Stop receipt") }
                preparation.open()
                await adoption?.value
                XCTAssertNil(live.activeRunOwnership)
                XCTAssertFalse(live.mcpFollowUpRunPending)
                try await AsyncTestWait.waitUntil("Stop retires the process route", timeout: 3) {
                    await manager.debugCachedRunID(for: connection.connectionID) == nil
                        && host.route.runRouteBindings.connectionID(forRunID: runID) == nil
                }
                XCTAssertNil(host.route.runRouteBindings.connectionID(forRunID: runID))
                XCTAssertTrue(originalPolicy.isConsumed)
                let successorID = UUID()
                live.installRunID(successorID)
                let successorAttempt = live.beginRunAttempt(source: "Claude successor process connection")
                let (successor, successorPolicy) = try await connect(successorID)
                await host.workspaceSwitchCleanup.delegate?.cleanupMCPRunRoutingForDiscardedSession(boundSessionID: sessionID, liveSession: live, explicitRunID: runID, reason: "late retired Claude cleanup fixture")
                await manager.cleanupRunRoutingState(ownedBy: originalPolicy)
                XCTAssertFalse(successorPolicy.isConsumed)
                try await callTree(successor, runID: successorID)
                XCTAssertTrue(live.endRunAttempt(ifCurrent: successorAttempt, source: "Claude route fixture complete"))
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    func testAdoptedTurnCleanupRetainsRegistrationBeforeListenerReplacement() async throws {
        let f = try await fixture()
        var receipts: [MCPRunRoutingCleanupReceipt] = []
        do {
            let manager = ServerNetworkManager.shared
            let route = f.harness.host.test_runtimeHost.route
            let runID = try XCTUnwrap(f.session.runID)
            let client = "adopted-cleanup-\(UUID().uuidString)"
            let installed = await manager.installClientConnectionPolicy(
                for: client, windowID: route.identity.routeID, restrictedTools: [], runID: runID,
                purpose: .agentModeRun, routingOwner: route
            )
            let original = try XCTUnwrap(installed)
            receipts.append(original)
            f.listener.routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([original])
            try await feed(assistant("original provider turn"), f.controller)
            await until("registered provider turn adopts") { f.session.runState == .running }
            XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID), "Adopting a provider turn does not turn pending policy into a connection")
            let ownership = try XCTUnwrap(f.session.activeRunOwnership)
            let teardown = try XCTUnwrap(f.session.claimRunAttemptTerminalTeardown(ownership: ownership, terminalState: .cancelled))
            let replaced = await manager.installClientConnectionPolicy(
                for: client, windowID: route.identity.routeID, restrictedTools: ["edit_file"], runID: runID,
                purpose: .agentModeRun, routingOwner: route
            )
            let successor = try XCTUnwrap(replaced)
            receipts.append(successor)
            f.listener.routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([successor])
            // Model the existing synchronous controller-detach boundary. Teardown already captured
            // the original terminal resources, so it must not consult the listener again after this.
            f.session.claudeController = nil
            await teardown()
            await teardown()
            f.session.claudeController = f.controller
            XCTAssertTrue(original.isConsumed)
            XCTAssertFalse(successor.isConsumed)
            let policy = await manager.debugRunPolicyState(for: runID)
            XCTAssertEqual(policy?.restrictedTools, ["edit_file"])
            try await feed(result("original-final"), f.controller)
            await until("original provider turn publishes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
            await f.harness.host.test_runtimeHost.cleanupRunRouting(.registered([successor]), reason: "fixture_complete")
            let finalPolicy = await manager.debugRunPolicyState(for: runID)
            XCTAssertNil(finalPolicy)
        } catch {
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
            await cleanup(f)
            throw error
        }
        await cleanup(f)
    }

    func testUnregisteredAdoptedRouteAcceptsOnlyWithoutBoundRouteAndRefusesBoundConsumedOrForeignTokens() async throws {
        struct ForeignCleanupToken: ClaudeControllerRoutingCleanupToken {}

        let f = try await fixture()
        let route = f.harness.host.test_runtimeHost.route
        let runID = try XCTUnwrap(f.session.runID)
        let coordinator = f.harness.host.test_runtimeHost.claudeCoordinator

        XCTAssertNil(f.listener.routingCleanup)
        XCTAssertEqual(
            coordinator.prepareAdoptedRunRoute(session: f.session, runID: runID, attemptID: UUID(), cleanup: nil),
            .unchanged
        )

        let receipt = MCPRunRoutingCleanupReceipt(
            managerIdentity: ObjectIdentifier(ServerNetworkManager.shared),
            policyID: UUID(),
            runID: runID,
            routeID: route.identity.routeID,
            routingAuthorityGeneration: 1,
            routingWaitGeneration: nil,
            routeOwner: route
        )
        let pendingToken = try XCTUnwrap(route.runRouteBindings.beginPendingPolicy(
            connectionID: UUID(),
            runID: runID,
            windowID: route.identity.routeID,
            cleanupReceipt: receipt
        ))
        _ = pendingToken
        XCTAssertEqual(
            coordinator.prepareAdoptedRunRoute(session: f.session, runID: runID, attemptID: UUID(), cleanup: nil),
            .refused,
            "Unregistered adoption must fail closed when a bound or pending MCP route exists for the run"
        )

        route.runRouteBindings.consumeCleanup(receipt)
        XCTAssertTrue(receipt.isConsumed)
        XCTAssertEqual(
            coordinator.prepareAdoptedRunRoute(session: f.session, runID: runID, attemptID: UUID(), cleanup: .registered([receipt])),
            .refused,
            "Consumed cleanup receipts must remain refused"
        )
        XCTAssertEqual(
            coordinator.prepareAdoptedRunRoute(session: f.session, runID: runID, attemptID: UUID(), cleanup: nil),
            .unchanged
        )

        let standalone = ClaudeAgentModeCoordinator.HostCapabilities(
            isSessionCurrent: { [session = f.session] in $0 === session },
            requestUIRefresh: { _, _ in },
            scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true },
            prependPendingHandoff: { text, _ in text },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
            acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        )
        XCTAssertEqual(standalone.prepareAdoptedRunRoute(f.session, runID, UUID(), nil), .unchanged)
        XCTAssertEqual(standalone.prepareAdoptedRunRoute(f.session, UUID(), UUID(), nil), .refused)
        XCTAssertEqual(standalone.prepareAdoptedRunRoute(f.session, runID, UUID(), .registered([receipt])), .refused)

        f.listener.routingCleanup = ForeignCleanupToken()
        try await feed(assistant("foreign cleanup token"), f.controller)
        await until("unrecognized routing cleanup token is refused and retired") { f.session.claudeController == nil }
        XCTAssertEqual(f.session.runState, .failed)
        await cleanup(f)
    }

    func testNextProviderAttemptWaitsForPriorTerminalPublication() async throws {
        let f = try await fixture(mcp: true)
        let gate = Gate()
        f.harness.host.test_mcp.test_terminalPublicationOverride = { revision, successor, session in
            await gate.wait()
            f.harness.host.test_mcp.test_terminalPublicationOverride = nil
            return await f.harness.host.test_mcp.publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let epochPreparation = Gate()
        f.harness.host.test_mcp.test_afterEpochBegan = { await epochPreparation.wait() }
        let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(bytes)
        await until("prior publication is held") { gate.isWaiting && f.listener.pendingProviderTurnID != nil }
        XCTAssertTrue(f.session.runLifecycle.terminalCommitInProgress)
        XCTAssertEqual(f.session.mcpControlContext?.currentEpoch, first.turnEpoch)
        XCTAssertNil(f.session.activeRunOwnership)
        gate.open()
        await until("handed-back turn is preparing its fresh epoch") { epochPreparation.isWaiting }
        XCTAssertTrue(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.harness.host.test_mcp.mcpSnapshot(for: f.session)?.status, .running)
        epochPreparation.open()
        await until("second starts after publication") { f.session.runState == .running && f.session.activeRunOwnership?.attemptID != first.attemptID }
        XCTAssertNotEqual(f.session.activeRunOwnership?.turnEpoch, first.turnEpoch)
        try await feed(result("second-final"), f.controller)
        await until("second publishes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
        await cleanup(f)
    }

    func testQueuedFollowUpIsRetainedWhenHandedBackProviderWorkWinsAdmission() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: false)
    }

    func testQueuedFollowUpSurvivesProviderArrivalDuringTerminalPublication() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: true)
    }

    func testHandedBackProviderTurnKeepsQueuedComposerAndFollowUpInOrder() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: true, withComposerTurn: true)
    }

    func testDeferredComposerAndFollowUpAreSentOnceInOrderAfterProviderFinishes() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let first = UUID(), next = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: first))
        await until("first provider turn is active") { session.claudeExpectedTurnIDs == [first] && listener.adoptionTask == nil }

        let turn = AgentQueuedComposerTurn(displayText: "local composer", tags: [], workflow: nil, workflowGeneration: 0)
        let fence = AgentRunStartStopFence(session: session)
        let composer = AgentTabSession.PendingInstruction(providerText: "first queued input", localDraftText: turn.displayText, stopFence: fence, queuedTurn: turn)
        let followUp = AgentTabSession.PendingInstruction(providerText: "second queued input", localDraftText: "another draft", stopFence: fence)
        session.pendingInstructions = [composer, followUp]
        let publication = Gate()
        h.host.test_mcp.test_terminalPublicationOverride = { revision, successor, session in
            await publication.wait()
            h.host.test_mcp.test_terminalPublicationOverride = nil
            return await h.host.test_mcp.publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        await controller.emit(.turnCompleted(turnID: first, status: .completed))
        await until("previous terminal result is held") { publication.isWaiting }
        await controller.emit(.providerTurnStarted(turnID: next))
        await until("provider has started its own second turn") { listener.pendingProviderTurnID == next }
        publication.open()
        await until("second provider turn takes over") { session.claudeExpectedTurnIDs == [next] && listener.adoptionTask == nil }
        let before = await controller.sentMessages
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(session.pendingInstructions, [composer, followUp])

        await controller.setTurnInFlight(false)
        await controller.emit(.turnCompleted(turnID: next, status: .completed))
        let ordered = [composer, followUp]
        var previous = next
        for (index, input) in ordered.enumerated() {
            let remaining = Array(ordered.dropFirst(index + 1))
            await until("the next queued input has its own turn") {
                session.pendingInstructions == remaining && session.claudeExpectedTurnIDs.count == 1
                    && !session.claudeExpectedTurnIDs.contains(previous)
            }
            previous = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let sent = await controller.sentMessages
            XCTAssertEqual(sent.count, index + 1)
            XCTAssertTrue(sent.last?.contains(input.providerText) == true)
            XCTAssertEqual(session.items.count(where: { $0.id == turn.id }), 1)
            await controller.completeLastTurn()
        }
        await until("queue settles") { session.runState == .completed && session.agentTask == nil && !session.runLifecycle.terminalCommitInProgress }
        let settled = await controller.sentMessages
        XCTAssertEqual(settled.count, ordered.count)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testFreshProviderTurnCannotTakePriorityOverUnrelatedQueuedWork() async throws {
        let f = try await fixture(mcp: true)
        let queued = AgentTabSession.PendingInstruction.providerOnly("unrelated queued work")
        f.session.pendingInstructions = [queued]
        try await feed(assistant("unrelated provider turn"), f.controller)
        await until("unrelated provider work is refused") { f.session.claudeController == nil }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertEqual(f.session.pendingInstructions, [queued])
        XCTAssertNil(f.session.mcpControlContext?.currentEpoch)
        await cleanup(f)
    }

    private func assertQueuedFollowUpSurvivesHandback(duringPublication: Bool, withComposerTurn: Bool = false) async throws {
        let f = try await fixture(mcp: true)
        let publication = Gate()
        f.harness.host.test_mcp.test_terminalPublicationOverride = { revision, successor, session in
            await publication.wait()
            f.harness.host.test_mcp.test_terminalPublicationOverride = nil
            return await f.harness.host.test_mcp.publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first provider attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let queued = AgentTabSession.PendingInstruction(providerText: "queued follow-up M", localDraftText: "local draft M", stopFence: .init(session: f.session), skipsSlashExpansion: true)
        var expected = [queued]
        if withComposerTurn {
            let turn = AgentQueuedComposerTurn(displayText: "next draft", tags: [], workflow: nil, workflowGeneration: 0)
            expected.insert(.init(providerText: "expanded draft", localDraftText: turn.displayText, stopFence: .init(session: f.session), queuedTurn: turn), at: 0)
        }
        f.session.pendingInstructions = expected
        if duringPublication {
            // Deliver the next turn only after the barrier owns the queued follow-up.
            try await feed(result("first-final"), f.controller)
            await until("prior attempt released its owner during publication") {
                publication.isWaiting && f.session.activeRunOwnership == nil
            }
            XCTAssertTrue(f.session.mcpFollowUpRunPending)
            try await feed(assistant("second"), f.controller)
        } else {
            let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
            await f.controller.test_handleConfigurationStdoutChunk(bytes)
        }
        await until("prior publication and provider handback are held") { publication.isWaiting && f.listener.pendingProviderTurnID != nil }
        let pendingTurn = f.listener.pendingProviderTurnID
        publication.open()
        let nextTurn = try XCTUnwrap(pendingTurn)
        await until("provider adoption wins and the follow-ups remain owed") {
            guard let current = f.session.activeRunOwnership else { return false }
            return f.session.runState == .running && current.attemptID != first.attemptID && f.session.pendingInstructions == expected
        }
        XCTAssertEqual(f.session.claudeExpectedTurnIDs, [nextTurn])
        XCTAssertFalse(f.session.items.contains { $0.kind == .user }, "No queued input has been sent")
        XCTAssertEqual(f.session.pendingInstructions, expected, "Order, drafts, original Stop fences and expansion policy must survive together")
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        XCTAssertTrue(f.session.pendingInstructions.isEmpty, "Only explicit Stop withdraws the retained follow-up")
        await cleanup(f)
    }

    func testStopWithdrawsHandedBackWorkWithoutBypassingPriorTerminalPublication() async throws {
        let f = try await fixture(mcp: true)
        let publication = Gate()
        f.harness.host.test_mcp.test_terminalPublicationOverride = { revision, successor, session in
            await publication.wait()
            f.harness.host.test_mcp.test_terminalPublicationOverride = nil
            return await f.harness.host.test_mcp.publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first provider attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(bytes)
        await until("prior publication and next adoption are held") { publication.isWaiting && f.listener.pendingProviderTurnID != nil }
        var stopReturned = false
        let stop = Task {
            await f.harness.host.cancelAgentRun(tabID: f.session.tabID, completion: .terminalTeardownCompleted)
            stopReturned = true
        }
        await until("pending provider work is detached") { f.session.claudeController == nil }
        XCTAssertFalse(stopReturned)
        XCTAssertEqual(f.session.runState, .completed, "Stop of unadopted work must not rewrite its predecessor's terminal outcome")
        publication.open()
        await stop.value
        XCTAssertFalse(f.session.runLifecycle.terminalCommitInProgress)
        XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, first)
        if case .accepted = f.session.runLifecycle.lastTerminalPublicationResult {} else { XCTFail("The predecessor still publishes its one accepted terminal result") }
        XCTAssertFalse(f.listener.isBusy)
        XCTAssertNil(f.session.activeRunOwnership)
        await cleanup(f)
    }

    func testUnexpectedStreamEndFailsOwnedProviderAttempt() async throws {
        let f = try await fixture()
        try await feed(assistant("unfinished"), f.controller)
        await until("provider attempt starts") { f.session.runState == .running }
        let owner = f.session.activeRunOwnership
        await f.controller.test_handleStdoutEOF()
        await until("EOF fails rather than silently idling or restarting") { f.session.runState == .failed && f.session.claudeController == nil }
        XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, owner)
        XCTAssertNil(f.listener.subscription)
        await cleanup(f)
    }

    func testPreparedSuccessorIsConsumedWithoutAnotherEpochTransition() async throws {
        let f = try await fixture(mcp: true)
        await f.harness.host.test_mcp.prepareWaitTrackingForRunStart(session: f.session, stopFence: .init(session: f.session))
        let prepared = try XCTUnwrap(f.session.mcpControlContext?.preparedEpoch)
        var preparations = 0
        f.harness.host.test_mcp.test_afterEpochBegan = { preparations += 1 }
        try await feed(assistant("prepared successor"), f.controller)
        await until("successor is adopted") { f.session.runState == .running }
        XCTAssertEqual(f.session.activeRunOwnership?.turnEpoch, prepared)
        XCTAssertNil(f.session.mcpControlContext?.preparedEpoch)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        XCTAssertEqual(preparations, 0)
        try await feed(result(), f.controller)
        await until("successor terminal is published") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
        await cleanup(f)
    }

    func testRebindRetiresPendingOwnerWithoutWritingIntoReplacementOrSecondWindow() async throws {
        let f = try await fixture(mcp: true)
        let other = try await fixture()
        let gate = Gate()
        f.harness.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
        try await feed(assistant("old binding"), f.controller)
        await until("old epoch preparation is held") { gate.isWaiting }
        let adoption = f.listener.adoptionTask
        _ = await f.harness.host.test_installPersistentSessionBinding(sessionID: UUID(), on: f.session)
        gate.open()
        await adoption?.value
        try await feed(assistant("stale work"), f.controller)
        try await feed(assistant("other window"), other.controller)
        try await feed(result("other-window-final"), other.controller)
        await until("other window independently settles") { other.session.runState == .completed && other.session.lastTerminalCommitRevision != nil }
        XCTAssertNil(f.session.claudeController)
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertTrue(f.session.items.isEmpty, "No refusal or stale output may write into the replacement binding")
        XCTAssertFalse(f.listener.isCurrent())
        XCTAssertTrue(other.session.items.contains { $0.text.contains("other-window-final") })
        await cleanup(f)
        await cleanup(other)
    }

    func testStopDuringEpochPreparationCannotReadoptOrRetainRunningMask() async throws {
        let f = try await fixture(mcp: true)
        var resume: CheckedContinuation<Void, Never>?
        f.harness.host.test_mcp.test_afterEpochBegan = {
            await withCheckedContinuation { resume = $0 }
        }
        try await feed(assistant("pending adoption"), f.controller)
        await until("epoch preparation is suspended") { resume != nil }
        XCTAssertTrue(f.listener.isBusy)
        XCTAssertTrue(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.harness.host.test_mcp.mcpSnapshot(for: f.session)?.status, .running)
        let busy = !f.harness.host.test_runtimeScope.settlement(for: f.session).canJoinHostDrain
        XCTAssertTrue(busy)
        let adoption = f.listener.adoptionTask
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        resume?.resume()
        resume = nil
        await adoption?.value
        await until("pending owner is retired") { !f.listener.isBusy && f.session.claudeController == nil }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertNil(f.session.agentTask)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        XCTAssertEqual(f.session.runState, .cancelled)
        XCTAssertNil(f.session.lastTerminalCommitRevision, "Withdrawing preparation must not synthesize a terminal attempt under the old epoch")
        if let context = f.session.mcpControlContext {
            let epoch = await AgentRunSessionStore.currentEpoch(for: context.registration)
            XCTAssertEqual(context.currentEpoch, epoch, "Accepted-but-cancelled preparation cannot strand the store ahead of its owner")
            XCTAssertEqual(context.preparedEpoch, epoch)
        }
        await cleanup(f)
    }

    // MARK: - PR 2: Cooperative Mid-Turn Steering Integration Tests

    private func startCooperativeSpyRun(
        cooperative: Bool = true,
        replacement: MonitorFakeNativeController? = nil
    ) async throws -> (
        harness: AgentSessionLinkRunnerHarness,
        session: AgentTabSession,
        controller: MonitorFakeNativeController,
        hostTurnID: UUID
    ) {
        let (h, session, controller, _) = try await spyFixture(replacement: replacement)
        await controller.setSupportsCooperativeSteering(cooperative)
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID,
            session: session,
            origin: h.startCommand(for: session),
            initialUserMessage: row.text,
            initialMessageForRun: row.text,
            attachments: [],
            initialUserItemID: row.id
        )
        await until("host turn A is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        if cooperative {
            await controller.emit(.runtimeInit(.init(
                sessionID: "monitor-native-session",
                tools: [],
                mcpServerStatuses: [:],
                initializeResponse: nil,
                supportsCooperativeSteering: true
            )))
            await until("cooperative capability is observed on session") {
                session.supportsClaudeCooperativeSteeringForCurrentController
            }
        }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        return (h, session, controller, hostID)
    }

    @discardableResult
    private func queueProductionClaudeSteer(
        _ text: String,
        in session: AgentTabSession,
        harness: AgentSessionLinkRunnerHarness,
        files: [AgentFileAttachment] = [],
        inputAdmission: AgentSessionProviderInputRuntime.Admission? = nil
    ) -> Bool {
        let row = AgentChatItem.user(text, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        session.composerStartCancellation?.recordOptimisticInput(row.id, on: session)
        guard let service = harness.host.test_execution else {
            XCTFail("Run service not initialized")
            return false
        }
        return harness.host.test_runtimeScope.startup.queueClaudeSteering(
            session: session,
            service: service,
            wrappedText: text,
            attachments: files,
            taggedFiles: [],
            draftText: text,
            userItem: row,
            localComposerCandidate: nil,
            skipsSlashExpansion: false,
            inputAdmission: inputAdmission
        )
    }

    /// Holds a steer at its route wait while still queued, or later at its send.
    private func installCooperativePreparationGate(
        _ gate: Gate,
        heldWhileQueued: Bool,
        for session: AgentTabSession,
        harness: AgentSessionLinkRunnerHarness
    ) {
        harness.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session },
            requestUIRefresh: { _, _ in },
            scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true },
            prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, routeWait in
                // Only the queued step may wait for a route, and only for a steer that is still wanted.
                guard routeWait?.isCurrent() != false else { return .superseded }
                if heldWhileQueued == (routeWait != nil) { await gate.wait() }
                return routeWait?.isCurrent() == false ? .superseded : .notRequired
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in true },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
            acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: harness.host.test_runtimeHost.providerBindingService)
    }

    /// The coordinator keeps only a weak reference.
    private var permissionPreferences: AgentModeProviderBindingService?

    /// Gives the session its own copy of the Claude settings its process was launched with.
    private func installPermissionPreferences(
        for session: AgentTabSession, harness: AgentSessionLinkRunnerHarness
    ) throws -> UserDefaults {
        let suite = "ClaudeMidTurnPermissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let launch = try XCTUnwrap(launchSettings(of: session, harness: harness))
        try ClaudeAgentToolPreferences.setPermissionMode(XCTUnwrap(launch.permissionMode), defaults: defaults)
        try ClaudeAgentToolPreferences.setBashToolEnabled(XCTUnwrap(launch.allowNativeBashTool), defaults: defaults)
        try ClaudeAgentToolPreferences.setMCPStrictModeEnabled(XCTUnwrap(launch.mcpStrictMode), defaults: defaults)
        let preferences = AgentModeProviderBindingService(preferences: .init(defaults: defaults))
        permissionPreferences = preferences
        harness.host.test_runtimeHost.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session },
            requestUIRefresh: { _, _ in },
            scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true },
            prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in .notRequired },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in true },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
            acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: preferences)
        XCTAssertFalse(harness.host.test_runtimeHost.claudeCoordinator.hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session))
        return defaults
    }

    private func launchSettings(
        of session: AgentTabSession, harness: AgentSessionLinkRunnerHarness
    ) -> ClaudeControllerLaunchSettings? {
        harness.host.test_runtimeHost.claudeCoordinator.lifecycleState.controllerLaunchSettingsByTabID[session.tabID]
    }

    private func fullAccessNoticeCount(in session: AgentTabSession) -> Int {
        session.items.count(where: { $0.kind == .system && $0.text == ClaudeCoordinatorPolicy.fullAccessWaitsMessage })
    }

    /// The running process cannot take either change. Both used to refuse every message until the turn ended.
    func testMidTurnMessageIsDeliveredWhileMoreAccessWaitsForTheNextLaunch() async throws {
        // The process must launch with Bash off, which is not the default in every product.
        let savedBash = ClaudeAgentToolPreferences.bashToolEnabled()
        ClaudeAgentToolPreferences.setBashToolEnabled(false)
        defer { ClaudeAgentToolPreferences.setBashToolEnabled(savedBash) }
        for turnsShellOn in [false, true] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(
                cooperative: true, replacement: MonitorFakeNativeController()
            )
            await controller.setTurnInFlight(true)
            let coordinator = h.host.test_runtimeHost.claudeCoordinator
            let defaults = try installPermissionPreferences(for: session, harness: h)
            let launched = try XCTUnwrap(launchSettings(of: session, harness: h))
            if turnsShellOn {
                XCTAssertEqual(launched.allowNativeBashTool, false)
                ClaudeAgentToolPreferences.setBashToolEnabled(true, defaults: defaults)
            } else {
                XCTAssertEqual(launched.permissionMode, "default")
                ClaudeAgentToolPreferences.setPermissionLevel(.fullAccess, defaults: defaults)
                controller.setPermissionAnswer { false }
            }
            coordinator.handlePermissionPreferencesChanged(for: session)

            XCTAssertTrue(queueProductionClaudeSteer("message B", in: session, harness: h))
            await until("B is sent into the running turn") { session.claudeExpectedTurnIDs.count == 2 }
            let deliveries = await controller.sentDeliveries
            XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
            XCTAssertEqual(session.draftText, "")
            XCTAssertFalse(session.items.contains { $0.kind == .error })
            XCTAssertEqual(fullAccessNoticeCount(in: session), 0)
            XCTAssertEqual(launchSettings(of: session, harness: h), launched, "The running process keeps its level")
            XCTAssertEqual(coordinator.claudeToolPermissionAdmission(for: session, appliedMode: "default"), .automatic)
            XCTAssertTrue(coordinator.hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session))

            let ids = session.claudeExpectedTurnIDs
            XCTAssertTrue(ids.contains(hostA))
            await controller.setTurnInFlight(false)
            await controller.emit(.turnsCompleted(turnIDs: Array(ids), status: .completed))
            await until("the turn ends") { session.runState == .completed && session.agentTask == nil }
            let runID = UUID()
            session.installRunID(runID)
            let outcome = await coordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(
                runID: runID, providerSessionID: "monitor-native-session", currency: session.persistentBindingTransitionToken()
            ))
            XCTAssertEqual(outcome, .ready)
            let relaunched = try XCTUnwrap(launchSettings(of: session, harness: h))
            XCTAssertEqual(relaunched.permissionMode, turnsShellOn ? "default" : "bypassPermissions")
            XCTAssertEqual(relaunched.allowNativeBashTool, turnsShellOn ? true : launched.allowNativeBashTool)
            await coordinator.shutdownClaudeSession(session)
        }
    }

    func testRefusedFullAccessSaysNothingWithoutARunningTurn() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(false)
        let defaults = try installPermissionPreferences(for: session, harness: h)
        controller.setPermissionAnswer { false }
        ClaudeAgentToolPreferences.setPermissionLevel(.fullAccess, defaults: defaults)
        h.host.test_runtimeHost.claudeCoordinator.handlePermissionPreferencesChanged(for: session)
        let settled = await h.host.test_runtimeHost.claudeCoordinator.awaitPermissionUpdates(for: session, while: { true })
        XCTAssertTrue(settled)
        XCTAssertEqual(fullAccessNoticeCount(in: session), 0)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testMidTurnSwitchToFullAccessAutoApprovesToolsWhileKeepingQuestionsAndPlanInteractive() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(
            config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default", allowNativeBashTool: false, mcpStrictMode: true),
            write: { writes.append($0) }
        )
        let coordinator = f.harness.host.test_runtimeHost.claudeCoordinator
        let launched = ClaudeControllerLaunchSettings(
            runtimeVariant: .standard,
            workspacePath: nil,
            permissionMode: "default",
            allowNativeBashTool: false,
            mcpStrictMode: true,
            allowsSessionToolGrants: true
        )
        coordinator.test_setControllerLaunchSettings(launched, for: f.session)

        let suite = "ClaudeMidTurnFullAccessAutoApproveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        ClaudeAgentToolPreferences.setPermissionMode("default", defaults: defaults)
        ClaudeAgentToolPreferences.setBashToolEnabled(false, defaults: defaults)
        ClaudeAgentToolPreferences.setMCPStrictModeEnabled(true, defaults: defaults)
        let preferences = AgentModeProviderBindingService(preferences: .init(defaults: defaults))
        permissionPreferences = preferences
        coordinator.installHostCapabilities(coordinator.hostCapabilities, providerBindingService: preferences)

        func permission(_ id: String, tool: String) -> [String: Any] {
            ["type": "control_request", "request_id": id, "request": [
                "subtype": "can_use_tool", "tool_name": tool, "input": ["command": "echo fixture"]
            ]]
        }

        func writtenApprovals() throws -> [(requestID: String, behavior: String)] {
            var decoded: [(String, String)] = []
            for index in 0 ..< writes.count {
                let data = try XCTUnwrap(writes.line(at: index))
                let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
                let requestID = try XCTUnwrap(envelope["request_id"] as? String)
                let response = try XCTUnwrap(envelope["response"] as? [String: Any])
                let behavior = try XCTUnwrap(response["behavior"] as? String)
                decoded.append((requestID, behavior))
            }
            return decoded
        }

        try await feed(permission("open-bash", tool: "Bash"), f.controller)
        await until("open Bash approval is presented") {
            f.session.pendingApprovals.map(\.itemID) == ["open-bash"] && f.session.runState == .waitingForApproval
        }
        try await feed(permission("open-plan", tool: "ExitPlanMode"), f.controller)
        await until("open plan approval is queued behind Bash") {
            f.session.pendingApprovals.map(\.itemID) == ["open-bash", "open-plan"]
        }
        XCTAssertEqual(writes.count, 0)

        ClaudeAgentToolPreferences.setPermissionLevel(.fullAccess, defaults: defaults)
        coordinator.handlePermissionPreferencesChanged(for: f.session)
        let settled = await coordinator.awaitPermissionUpdates(for: f.session, while: { true })
        XCTAssertTrue(settled)
        await until("open Bash card is auto-approved and cleared") {
            f.session.pendingApprovals.map(\.itemID) == ["open-plan"]
        }
        let openApprovals = try writtenApprovals()
        XCTAssertEqual(openApprovals.map(\.requestID), ["open-bash"])
        XCTAssertEqual(openApprovals.map(\.behavior), ["allow"])
        XCTAssertEqual(f.session.runState, .waitingForApproval)
        XCTAssertEqual(fullAccessNoticeCount(in: f.session), 0)
        XCTAssertEqual(launchSettings(of: f.session, harness: f.harness), launched)

        try await feed(permission("next-write", tool: "Write"), f.controller)
        await until("subsequent Write tool prompt is auto-approved") { writes.count == 2 }
        let afterWrite = try writtenApprovals()
        XCTAssertEqual(afterWrite.map(\.requestID), ["open-bash", "next-write"])
        XCTAssertEqual(afterWrite.map(\.behavior), ["allow", "allow"])
        XCTAssertEqual(f.session.pendingApprovals.map(\.itemID), ["open-plan"])

        try await feed(permission("next-ask", tool: "AskUserQuestion"), f.controller)
        try await feed(permission("next-ask-user", tool: "ask_user"), f.controller)
        await until("user questions remain interactive under mid-turn Full Access") {
            f.session.pendingApprovals.map(\.itemID) == ["open-plan", "next-ask", "next-ask-user"]
        }
        XCTAssertEqual(writes.count, 2)

        ClaudeAgentToolPreferences.setPermissionLevel(.requireApproval, defaults: defaults)
        coordinator.handlePermissionPreferencesChanged(for: f.session)
        let downgraded = await coordinator.awaitPermissionUpdates(for: f.session, while: { true })
        XCTAssertTrue(downgraded)
        try await feed(permission("after-downgrade", tool: "Bash"), f.controller)
        await until("lowering back to Require Approval stops auto-approving tools") {
            f.session.pendingApprovals.map(\.itemID) == ["open-plan", "next-ask", "next-ask-user", "after-downgrade"]
        }
        XCTAssertEqual(writes.count, 2)
        await cleanup(f)
    }

    func testClaudeTurnSettlesWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(AgentSessionActor.isRunningOffMain, "This launch runs sessions on the main thread")

        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(
            config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default", allowNativeBashTool: false, mcpStrictMode: true),
            write: { writes.append($0) }
        )
        let coordinator = f.harness.host.test_runtimeHost.claudeCoordinator
        coordinator.test_setControllerLaunchSettings(.init(
            runtimeVariant: .standard,
            workspacePath: nil,
            permissionMode: "default",
            allowNativeBashTool: false,
            mcpStrictMode: true,
            allowsSessionToolGrants: true
        ), for: f.session)

        let suite = "ClaudeBlockedMainTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        ClaudeAgentToolPreferences.setPermissionLevel(.fullAccess, defaults: defaults)
        ClaudeAgentToolPreferences.setBashToolEnabled(false, defaults: defaults)
        ClaudeAgentToolPreferences.setMCPStrictModeEnabled(true, defaults: defaults)
        let preferences = AgentModeProviderBindingService(preferences: .init(defaults: defaults))
        permissionPreferences = preferences
        coordinator.installHostCapabilities(coordinator.hostCapabilities, providerBindingService: preferences)
        coordinator.handlePermissionPreferencesChanged(for: f.session)
        let settledPolicy = await coordinator.awaitPermissionUpdates(for: f.session, while: { true })
        XCTAssertTrue(settledPolicy)

        let assistantData = try JSONSerialization.data(withJSONObject: assistant("off-main reply"))
        let permissionData = try JSONSerialization.data(withJSONObject: [
            "type": "control_request",
            "request_id": "off-main-bash",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo ok"]]
        ])
        let resultData = try JSONSerialization.data(withJSONObject: result("off-main reply"))

        let session = f.session
        let controller = f.controller
        let releaseMain = DispatchSemaphore(value: 0)
        let completedWhileMainBlocked = await Task.detached { () -> Bool in
            defer { releaseMain.signal() }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    continuation.resume()
                    _ = releaseMain.wait(timeout: .now() + 10)
                }
            }

            await controller.test_receiveConfigurationResponseLine(assistantData)
            await controller.test_receiveConfigurationResponseLine(permissionData)
            await controller.test_receiveConfigurationResponseLine(resultData)

            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                let state = await session.runState
                let hasTask = await session.agentTask != nil
                if state == .completed, !hasTask, writes.count >= 1 {
                    return true
                }
                await Task.yield()
            }
            return false
        }.value

        XCTAssertTrue(completedWhileMainBlocked, "Claude events, permission auto-approval, and turn settlement must finish off main")
        XCTAssertEqual(f.session.runState, .completed)
        XCTAssertTrue(f.session.items.contains { $0.kind == .assistant && $0.text.contains("off-main reply") })
        XCTAssertTrue(f.session.pendingApprovals.isEmpty)
        XCTAssertEqual(writes.count, 1)
        await cleanup(f)
    }

    func testMidTurnMessageWaitsForALowerLevelToBeConfirmed() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let coordinator = h.host.test_runtimeHost.claudeCoordinator
        let defaults = try installPermissionPreferences(for: session, harness: h)
        controller.setPermissionAnswer { true }
        ClaudeAgentToolPreferences.setPermissionLevel(.autoApproveEdits, defaults: defaults)
        coordinator.handlePermissionPreferencesChanged(for: session)
        await until("the process takes the first level") { self.launchSettings(of: session, harness: h)?.permissionMode == "acceptEdits" }

        let confirmation = Gate()
        controller.setPermissionAnswer { await confirmation.wait()
            return true
        }
        ClaudeAgentToolPreferences.setPermissionLevel(.requireApproval, defaults: defaults)
        coordinator.handlePermissionPreferencesChanged(for: session)
        XCTAssertTrue(queueProductionClaudeSteer("message B", in: session, harness: h))
        await until("the process is asked for the lower level") { confirmation.isWaiting }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        let sentBefore = await controller.sentCount
        XCTAssertEqual(sentBefore, 1, "Nothing is sent before the lower level is confirmed")
        XCTAssertFalse(session.items.contains { $0.kind == .error })

        confirmation.open()
        await until("B is sent once the level is confirmed") { session.claudeExpectedTurnIDs.count == 2 }
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
        XCTAssertEqual(launchSettings(of: session, harness: h)?.permissionMode, "default")
        XCTAssertEqual(session.draftText, "")
        await coordinator.shutdownClaudeSession(session)
    }

    /// Changes the level, holds the process's answer, and queues each message behind it.
    private func holdPermissionChange(
        answering applied: Bool, for messages: [String], in session: AgentTabSession,
        controller: MonitorFakeNativeController, defaults: UserDefaults, harness: AgentSessionLinkRunnerHarness
    ) async -> Gate {
        let confirmation = Gate()
        controller.setPermissionAnswer {
            await confirmation.wait()
            return applied
        }
        ClaudeAgentToolPreferences.setPermissionLevel(.autoApproveEdits, defaults: defaults)
        harness.host.test_runtimeHost.claudeCoordinator.handlePermissionPreferencesChanged(for: session)
        for message in messages {
            XCTAssertTrue(queueProductionClaudeSteer(message, in: session, harness: harness))
        }
        await until("the first message waits for the answer") {
            confirmation.isWaiting && session.pendingClaudeSteeringInstructions.map(\.draftText) == Array(messages.dropFirst())
        }
        return confirmation
    }

    /// A composer message comes back with its files and one reason. A start that has no composer message,
    /// or whose message can't be withdrawn because something follows it, keeps its row and shows an error.
    func testClaudeStartRefusedBeforeItsFirstTurnSaysWhyUnlessStopped() async throws {
        let cases: [(change: String, expected: AgentRunStartEndReason?)] = [
            ("early", .hostResourcesChanged), ("answered", .hostResourcesChanged),
            ("workspace", .workspaceChanged), ("resources", .hostResourcesChanged),
            ("withdrawn", .sendWithdrawn), ("stop", nil)
        ]
        for (change, expected) in cases {
            for fromComposer in [true, false] {
                let label = "\(change), composer: \(fromComposer)"
                let (h, session, controller, _) = try await spyFixture(mcp: true)
                // Everything is current until the last check before the send, except in the early case.
                var reachedFinalCheck = false
                var endedEarly = false
                let launch = try AgentProviderLaunchInput(
                    origin: h.startCommand(for: session), workspace: h.workspace, bindings: [],
                    resourcesAreCurrent: { !endedEarly && !(reachedFinalCheck && change == "resources") },
                    validateResources: {
                        reachedFinalCheck = true
                        if change == "stop" { session.stopState.invalidateScheduledStarts() }
                        return change != "workspace"
                    }
                ).retainingDispatchAuthority(AgentDispatchFence { !(reachedFinalCheck && change == "withdrawn") }, observation: nil)
                let file = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
                let row = AgentChatItem.user("host A", attachments: [file], sequenceIndex: session.nextSequenceIndex)
                session.appendItem(row)
                let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
                service.testAtClaudeStartupBoundary = {
                    guard ["early", "answered"].contains(change), $0 == .toolTrackingCompleted, !endedEarly else { return }
                    endedEarly = true
                    if change == "answered" { session.appendItem(.assistant("Late note", sequenceIndex: session.nextSequenceIndex)) }
                }
                try await h.host.test_composeRunService(service).startRun(
                    tabID: session.tabID, session: session, origin: h.startCommand(for: session), providerLaunchInput: launch,
                    initialUserMessage: row.text, initialMessageForRun: row.text, attachments: [file],
                    initialUserItemID: fromComposer ? row.id : nil
                )
                await until("the refused start ends: \(label)") { session.runState == .cancelled && session.activeRunOwnership == nil }
                await session.agentTask?.value

                let returns = fromComposer && expected != nil && change != "answered"
                if expected != nil {
                    // The message goes back, or its reason is added, just after the run has ended.
                    await untilAsync("the refusal is shown: \(label)") {
                        if returns {
                            return await h.host.draftRestorationEvent != nil
                        }
                        return session.items.contains { $0.kind == .error }
                    }
                }
                let sent = await controller.sentCount
                XCTAssertEqual(sent, 0, label)
                XCTAssertEqual(session.items.contains { $0.id == row.id }, !returns, label)
                XCTAssertEqual(h.host.test_drafts.text(for: session.tabID), returns ? "host A" : "", label)
                XCTAssertEqual(session.pendingFileAttachments, returns ? [file] : [], label)
                let restorationMessage = await h.host.draftRestorationEvent?.message
                XCTAssertEqual(restorationMessage, returns ? expected?.message : nil, label)
                XCTAssertEqual(
                    session.items.filter { $0.kind == .error }.map(\.text), returns ? [] : expected.map { [$0.message] } ?? [], label
                )
                let result = h.host.test_mcp.mcpSnapshot(for: session, canonicalTerminalState: .cancelled)
                XCTAssertEqual(result?.statusText, returns ? "Run cancelled." : expected?.message ?? "Run cancelled.", label)
                await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
            }
        }
    }

    func testStopDuringAStartReturnsOnlyAMessageClaudeNeverGot() async throws {
        for isSent in [false, true] {
            let (h, session, controller, _) = try await spyFixture(mcp: true)
            let file = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
            let row = AgentChatItem.user("host A", attachments: [file], sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            var stop: Task<Void, Never>?
            func pressStop() {
                stop = Task { await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted) }
            }
            service.testAtClaudeStartupBoundary = { if !isSent, $0 == .toolTrackingCompleted { pressStop() } }
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [file], initialUserItemID: row.id
            )
            if isSent {
                await until("Claude has the message") { !session.claudeExpectedTurnIDs.isEmpty }
                pressStop()
            }
            await until("the run is stopped") { session.runState == .cancelled && session.activeRunOwnership == nil }
            await stop?.value
            await session.agentTask?.value
            if !isSent {
                await until("the message is back") { !session.items.contains { $0.id == row.id } }
            }

            let sent = await controller.sentCount
            XCTAssertEqual(sent, isSent ? 1 : 0)
            XCTAssertEqual(session.items.contains { $0.id == row.id }, isSent)
            XCTAssertEqual(h.host.test_drafts.text(for: session.tabID), isSent ? "" : "host A")
            XCTAssertEqual(session.pendingFileAttachments, isSent ? [] : [file])
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testStopReturnsMessagesHeldForAPermissionChange() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let defaults = try installPermissionPreferences(for: session, harness: h)
        let confirmation = await holdPermissionChange(
            answering: false, for: ["message B", "message C"], in: session, controller: controller, defaults: defaults, harness: h
        )

        await h.host.cancelAgentRun(tabID: session.tabID, completion: .terminalTeardownCompleted)
        XCTAssertEqual(session.runState, .cancelled)
        confirmation.open()
        await until("both messages are back in the composer") { session.draftText == "message B\nmessage C" }
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 1, "Neither message was sent")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testProcessExitReturnsMessagesHeldForAPermissionChange() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let defaults = try installPermissionPreferences(for: session, harness: h)
        let confirmation = await holdPermissionChange(
            answering: false, for: ["message B", "message C"], in: session, controller: controller, defaults: defaults, harness: h
        )

        await controller.shutdown()
        await until("the run ends with the process") { !session.runState.isActive && session.activeRunOwnership == nil }
        confirmation.open()
        await until("both messages are back in the composer") { session.draftText == "message B\nmessage C" }
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 1, "Neither message was sent")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testMessagesWaitForASecondPermissionChangeAndAreSentOnce() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let defaults = try installPermissionPreferences(for: session, harness: h)
        let first = await holdPermissionChange(
            answering: true, for: ["message B", "message C"], in: session, controller: controller, defaults: defaults, harness: h
        )

        let second = Gate()
        controller.setPermissionAnswer {
            await second.wait()
            return true
        }
        ClaudeAgentToolPreferences.setPermissionLevel(.requireApproval, defaults: defaults)
        h.host.test_runtimeHost.claudeCoordinator.handlePermissionPreferencesChanged(for: session)
        await until("the process is asked for the second level") { second.isWaiting }
        first.open()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        let sentBefore = await controller.sentCount
        XCTAssertEqual(sentBefore, 1, "The first answer does not release messages held for the second")

        second.open()
        await until("both messages are sent") { session.claudeExpectedTurnIDs.count == 3 }
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.count(where: { $0.contains("message B") }), 1)
        XCTAssertEqual(sent.count(where: { $0.contains("message C") }), 1)
        XCTAssertEqual(session.draftText, "")
        XCTAssertEqual(launchSettings(of: session, harness: h)?.permissionMode, "default")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerRecoversDequeuedDraftOnlyForTheOwnerAfterPredecessorCompletes() async throws {
        for (ownsCleanup, heldWhileQueued) in [(true, true), (true, false), (false, true), (false, false)] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)
            let gate = Gate()
            installCooperativePreparationGate(gate, heldWhileQueued: heldWhileQueued, for: session, harness: h)
            let original = AgentFileAttachment(source: .url("https://example.invalid/original.png"))
            let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
            var current = true
            XCTAssertTrue(queueProductionClaudeSteer(
                "never sent", in: session, harness: h, files: [original],
                inputAdmission: .init(isCurrent: { current }, ownsCleanup: { ownsCleanup })
            ))
            await until("B suspends in route preparation") { gate.isWaiting }
            XCTAssertEqual(session.pendingClaudeSteeringInstructions.map(\.draftText), heldWhileQueued ? ["never sent"] : [])
            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
            await until("A completes with B still held") { !session.claudeExpectedTurnIDs.contains(hostA) }
            XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds())
            session.draftText = "new text"
            session.pendingFileAttachments = [newer]
            current = false
            gate.open()
            await until("B refused without dispatch and A settled") {
                session.runState == .completed && session.agentTask == nil && session.claudeSteeringFlushTask == nil
            }
            XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds())
            XCTAssertEqual(session.draftText, ownsCleanup ? "never sent\nnew text" : "new text")
            XCTAssertEqual(session.pendingFileAttachments, ownsCleanup ? [original, newer] : [newer])
            let count = await controller.sentCount
            XCTAssertEqual(count, 1)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCooperativeSteerDefersSettlementWhenACompletesDuringSuspendedBPreparation() async throws {
        try await assertCooperativeSteerDefersSettlement(heldWhileQueued: true)
        try await assertCooperativeSteerDefersSettlement(heldWhileQueued: false)
    }

    private func assertCooperativeSteerDefersSettlement(heldWhileQueued: Bool) async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let prepGate = Gate()
        installCooperativePreparationGate(prepGate, heldWhileQueued: heldWhileQueued, for: session, harness: h)

        XCTAssertTrue(queueProductionClaudeSteer("coop B", in: session, harness: h))
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty, "Cooperative steering must not claim superseding protection")
        XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds(), "Cooperative hold must be acquired synchronously on acceptance")

        // Suspended in preparation BEFORE beginInputHandoff, so A's completion is consumed immediately.
        await until("B is suspended in cooperative preparation") { prepGate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
        await until("A is removed from expected turns while hold keeps run active") {
            !session.claudeExpectedTurnIDs.contains(hostA)
        }
        XCTAssertTrue(session.runState.isActive, "Cooperative hold must keep run active while B is preparing")

        prepGate.open()
        await until("B registers in expected turns and releases hold") {
            !session.claudeExpectedTurnIDs.isEmpty && !session.hasActiveClaudeCooperativeSettlementHolds()
        }
        let hostB = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        await controller.emit(.turnsCompleted(turnIDs: [hostB], status: .completed))
        await until("run settles completed") { session.runState == .completed && session.agentTask == nil }

        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
        let calls = await controller.inputBoundaryCalls
        XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, "Cooperative steering must not interrupt")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesPredecessorFailureWhenBSucceeds() async throws {
        try await assertCooperativeSteerPreservesPredecessorFailure(heldWhileQueued: true)
        try await assertCooperativeSteerPreservesPredecessorFailure(heldWhileQueued: false)
    }

    private func assertCooperativeSteerPreservesPredecessorFailure(heldWhileQueued: Bool) async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let prepGate = Gate()
        installCooperativePreparationGate(prepGate, heldWhileQueued: heldWhileQueued, for: session, harness: h)

        XCTAssertTrue(queueProductionClaudeSteer("coop B", in: session, harness: h))
        // Suspended in preparation BEFORE beginInputHandoff, so A's failure is consumed immediately.
        await until("B is suspended in cooperative preparation") { prepGate.isWaiting }

        // A fails before B registers; cooperative B must NOT mask or wipe A's failure.
        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .failed))
        await until("A failure is consumed while hold keeps run active") {
            !session.claudeExpectedTurnIDs.contains(hostA)
        }
        XCTAssertTrue(session.runState.isActive)

        prepGate.open()
        await until("B registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostB = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        await controller.emit(.turnsCompleted(turnIDs: [hostB], status: .completed))
        await until("aggregate outcome settles as failed") { session.runState == .failed && session.agentTask == nil }

        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count { $0.contains("coop B") }, 1)
        XCTAssertEqual(session.draftText, "", "a delivered steer is not also returned")
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeTwoHoldsWithdrawingOneKeepsRunActiveUntilSecondSettles() async throws {
        let cases: [(NativeAgentRuntimeTurnStatus, Bool)] = [
            (.completed, true), (.completed, false), (.failed, true), (.failed, false)
        ]
        for (predecessorStatus, heldWhileQueued) in cases {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)
            let prepGate = Gate()
            installCooperativePreparationGate(prepGate, heldWhileQueued: heldWhileQueued, for: session, harness: h)

            let b1Current = false
            var b2Current = true
            // Hold flush while both B1 and B2 are queued so both acquire cooperative holds via production admission.
            session.isMCPInstructionDispatchInProgress = true
            XCTAssertTrue(queueProductionClaudeSteer(
                "coop B1",
                in: session,
                harness: h,
                inputAdmission: .init(isCurrent: { b1Current }, ownsCleanup: { false })
            ))
            XCTAssertTrue(queueProductionClaudeSteer(
                "coop B2",
                in: session,
                harness: h,
                inputAdmission: .init(isCurrent: { b2Current }, ownsCleanup: { false })
            ))
            XCTAssertEqual(session.claudeCooperativeSettlementHolds?.holdIDs.count, 2)
            let b2ID = try XCTUnwrap(session.pendingClaudeSteeringInstructions.last?.id)

            // A completes while both holds are active.
            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: predecessorStatus))
            await until("A is consumed while 2 holds are active") {
                !session.claudeExpectedTurnIDs.contains(hostA)
            }
            XCTAssertTrue(session.runState.isActive)

            // Run production flush: B1 is stale and withdrawn by production restoreQueuedClaudeSteeringDrafts;
            // B2 proceeds to preparation and holds on prepGate.
            session.isMCPInstructionDispatchInProgress = false
            let started = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(started)
            await until("B1 withdrawn via production flush while B2 holds in preparation") {
                prepGate.isWaiting && session.claudeCooperativeSettlementHolds?.holdIDs == [b2ID]
            }
            XCTAssertTrue(session.runState.isActive, "Second cooperative hold must keep run active after B1's production withdrawal")

            // Invalidate B2's admission and release preparation gate so production withdrawal releases the final hold.
            b2Current = false
            prepGate.open()

            let expectedState: AgentSessionRunState = predecessorStatus == .failed ? .failed : .completed
            await until("final production hold withdrawal settles retained outcome") {
                session.runState == expectedState && session.agentTask == nil
            }
            XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, expectedState)
            XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds())
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Neither withdrawn cooperative instruction may write")
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCooperativeCompletionRacingHostRegistrationSettlesViaInputHandoff() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        await controller.setImmediateReplyDuringSend(true)

        XCTAssertTrue(queueProductionClaudeSteer("coop racing B", in: session, harness: h))
        await until("B immediate completion is delivered after handoff registration") {
            session.items.contains { $0.text.contains("immediate-steer-reply") }
        }
        // A is still outstanding; run must stay active until A completes.
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(hostA))

        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
        await until("run settles cleanly once A completes") {
            session.runState == .completed && session.agentTask == nil
        }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesPendingApprovalActionable() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)

        let approval = AgentApprovalRequest(
            id: UUID(),
            requestID: .claudeControl("approval-receipt-1"),
            method: "control/can_use_tool",
            kind: .commandExecution,
            threadID: "monitor-native-session",
            turnID: "turn-1",
            itemID: "toolu_approval",
            reason: "Run command",
            command: "echo hi",
            cwd: nil,
            grantRoot: nil,
            details: []
        )
        await controller.emit(.approvalRequest(approval))
        await until("session enters waitingForApproval") {
            session.runState == .waitingForApproval && session.pendingApproval?.id == approval.id
        }

        XCTAssertTrue(queueProductionClaudeSteer("coop while waiting approval", in: session, harness: h))
        await until("cooperative steer is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }

        XCTAssertEqual(session.runState, .waitingForApproval, "Cooperative steering must not synthesize .running over .waitingForApproval")
        XCTAssertEqual(session.pendingApproval?.id, approval.id, "Pending approval must remain actionable")
        let responses = await controller.permissionResponses
        XCTAssertTrue(responses.isEmpty, "Cooperative steering must not cancel pending permissions")

        // User can still approve the preserved permission request.
        await controller.respondToPermissionRequest(id: "approval-receipt-1", decision: .accept)
        let afterApprove = await controller.permissionResponses
        XCTAssertEqual(afterApprove.count, 1)
        XCTAssertEqual(afterApprove.first?.id, "approval-receipt-1")
        XCTAssertEqual(afterApprove.first?.decision, .accept)

        let expectedIDs = Array(session.claudeExpectedTurnIDs)
        XCTAssertTrue(expectedIDs.contains(hostA))
        await controller.emit(.turnsCompleted(turnIDs: expectedIDs, status: .completed))
        await until("run completes after approval") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testAnsweredApprovalSendsWaitingMessageCooperatively() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let approval = AgentApprovalRequest(
            requestID: .claudeControl("approval-before-steer"), method: "control/can_use_tool", kind: .commandExecution,
            threadID: "monitor-native-session", turnID: "turn-1", itemID: "toolu_approval", command: "echo hi"
        )
        await controller.emit(.approvalRequest(approval))
        await until("the approval is shown") { session.runState == .waitingForApproval && session.pendingApproval?.id == approval.id }

        for text in ["message B", "message C"] {
            let queued = await h.host.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: text, delivery: .steerWhenReady)
            XCTAssertEqual(queued, .queued)
        }
        XCTAssertEqual(session.userQueuedComposerMessages(canPromote: { _ in false }).map(\.sendsWhenReady), [true, true])
        let sentBefore = await controller.sentCount
        XCTAssertEqual(sentBefore, 1, "Nothing is sent over the approval")

        let command = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(session.activeAgentSessionID)))
        let interactions = try XCTUnwrap(h.host.test_interactions)
        XCTAssertTrue(interactions.submitApprovalDecision(command: command, requestID: approval.id, decision: .accept))
        await until("both messages are sent") { session.claudeExpectedTurnIDs.count == 3 }
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(hostA))
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext, .cooperativeNext])
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 3)
        XCTAssertTrue(sent.dropFirst().first?.contains("message B") == true)
        XCTAssertTrue(sent.last?.contains("message C") == true)
        let calls = await controller.inputBoundaryCalls
        XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") })

        await controller.emit(.turnsCompleted(turnIDs: Array(session.claudeExpectedTurnIDs), status: .completed))
        await until("the run completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    private func lateApproval(_ receipt: String) -> AgentApprovalRequest {
        AgentApprovalRequest(
            id: UUID(),
            requestID: .claudeControl(receipt),
            method: "control/can_use_tool",
            kind: .commandExecution,
            threadID: "monitor-native-session",
            turnID: "turn-1",
            itemID: receipt,
            reason: "Run command",
            command: "echo hi",
            cwd: nil,
            grantRoot: nil,
            details: []
        )
    }

    /// Starts a run and types "early steer" while its first message is still being written. The turn
    /// is then in flight, and the steer stays queued until the caller starts its flush.
    private func startRunWithAnEarlySteer() async throws -> (
        AgentSessionLinkRunnerHarness, AgentTabSession, MonitorFakeNativeController, AgentModeRunService
    ) {
        let (h, session, controller, _) = try await spyFixture()
        let opening = Gate()
        await controller.setSendSuspension { await opening.wait() }
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID,
            session: session,
            origin: h.startCommand(for: session),
            initialUserMessage: row.text,
            initialMessageForRun: row.text,
            attachments: [],
            initialUserItemID: row.id
        )
        await until("the first message is being written") { opening.isWaiting }

        // Keep the flush back until the approval is on screen.
        session.isMCPInstructionDispatchInProgress = true
        XCTAssertTrue(queueProductionClaudeSteer("early steer", in: session, harness: h))
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.first?.deliveryMode, .legacyInterrupt)
        await controller.setSendSuspension {}
        opening.open()
        await until("host turn A is registered and claimed by the steer") {
            session.claudeAcceptedHostTurnIDs.count == 1 && !session.claudeSupersedingProtectedTurnIDs.isEmpty
        }
        await controller.setTurnInFlight(true)
        return (h, session, controller, service)
    }

    /// Returns once the steer has been taken from the queue and put back.
    private func startFlushUntilTheSteerIsHeld(
        session: AgentTabSession, service: AgentModeRunService
    ) async throws -> AgentTabSession.ClaudeSteeringFlushTask {
        var wasTaken = false
        let changes = session.monitorObservationSignal.sink { _ in
            if session.pendingClaudeSteeringInstructions.isEmpty { wasTaken = true }
        }
        defer { changes.cancel() }
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        let flush = try XCTUnwrap(session.claudeSteeringFlushTask)
        await until("the steer is held") { wasTaken && session.pendingClaudeSteeringInstructions.count == 1 }
        return flush
    }

    /// Claude reports cooperative support only once its turn has begun. A steer queued before that
    /// must not keep the interrupting delivery, which would cancel an approval that appeared since.
    func testSteerQueuedDuringStartupKeepsAnApprovalWhenSupportIsKnownLate() async throws {
        for sessionHasSeenSupport in [true, false] {
            let (h, session, controller, service) = try await startRunWithAnEarlySteer()
            await controller.setSupportsCooperativeSteering(true)
            if sessionHasSeenSupport {
                await controller.emit(.runtimeInit(.init(
                    sessionID: "monitor-native-session",
                    tools: [],
                    mcpServerStatuses: [:],
                    initializeResponse: nil,
                    supportsCooperativeSteering: true
                )))
            }
            let approval = lateApproval("late-support-receipt")
            await controller.emit(.approvalRequest(approval))
            await until("the approval is on screen") { session.pendingApproval?.id == approval.id }
            XCTAssertEqual(session.supportsClaudeCooperativeSteeringForCurrentController, sessionHasSeenSupport)

            session.isMCPInstructionDispatchInProgress = false
            let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await session.claudeSteeringFlushTask?.task.value

            let label = "session has seen support: \(sessionHasSeenSupport)"
            XCTAssertEqual(session.pendingApproval?.id, approval.id, label)
            XCTAssertEqual(session.runState, .waitingForApproval, label)
            let responses = await controller.permissionResponses
            XCTAssertTrue(responses.isEmpty, label)
            let calls = await controller.inputBoundaryCalls
            XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, label)
            let deliveries = await controller.sentDeliveries
            XCTAssertEqual(deliveries, [.standard, .cooperativeNext], label)
            let sent = await controller.sentMessages
            XCTAssertEqual(sent.count { $0.contains("early steer") }, 1, label)
            XCTAssertEqual(session.draftText, "", label)
            XCTAssertFalse(session.items.contains { $0.kind == .error }, label)
            XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty, "Turn A is no longer superseded; \(label)")
            XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds(), label)

            await controller.emit(.turnsCompleted(turnIDs: Array(session.claudeExpectedTurnIDs), status: .completed))
            await until("the run completes") { session.runState == .completed && session.agentTask == nil }
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    /// Without cooperative support a steer interrupts, but never past an approval its sender had not seen.
    func testSteerWaitsForAnApprovalThatAppearedAfterItWasTyped() async throws {
        for decision in [AgentApprovalDecision.accept, .decline, .cancel] {
            let label = "\(decision)"
            let (h, session, controller, service) = try await startRunWithAnEarlySteer()
            let first = lateApproval("first-receipt")
            let second = lateApproval("second-receipt")
            await controller.emit(.approvalRequest(first))
            await controller.emit(.approvalRequest(second))
            await until("both approvals are pending") { session.pendingApprovals.count == 2 }

            session.isMCPInstructionDispatchInProgress = false
            let flush = try await startFlushUntilTheSteerIsHeld(session: session, service: service)

            let command = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(session.activeAgentSessionID)))
            // Answering the one that is not at the front must not release the steer early.
            for (approval, remaining) in [(second, [first]), (first, [])] {
                for _ in 0 ..< 50 {
                    await Task.yield()
                }
                let calls = await controller.inputBoundaryCalls
                XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, label)
                let sent = await controller.sentCount
                XCTAssertEqual(sent, 1, "Only the first message has gone out; \(label)")
                let interactions = try XCTUnwrap(h.host.test_interactions)
                XCTAssertTrue(interactions.submitApprovalDecision(
                    command: command, requestID: approval.id, decision: decision
                ), label)
                XCTAssertEqual(session.pendingApprovals, remaining, label)
            }
            await flush.task.value

            let responses = await controller.permissionResponses
            XCTAssertEqual(responses.map(\.id), ["second-receipt", "first-receipt"], "Only the user's answers; \(label)")
            XCTAssertEqual(responses.map(\.decision), [decision, decision], label)
            let deliveries = await controller.sentDeliveries
            XCTAssertEqual(deliveries, [.standard, .standard], label)
            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count { $0.contains("early steer") }, 1, label)
            let calls = await controller.inputBoundaryCalls
            XCTAssertEqual(calls.last { $0 != "send" }, "interrupt:interrupt", "It interrupts only after the answers; \(label)")
            XCTAssertEqual(session.draftText, "", label)
            XCTAssertFalse(session.items.contains { $0.kind == .error }, label)
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    /// A send can wait on its workspace before it is queued. Its sender saw only what was on screen at Send.
    func testSteerCountsOnlyApprovalsOnScreenWhenItWasSent() async throws {
        let (h, session, controller, service) = try await startRunWithAnEarlySteer()
        await controller.emit(.approvalRequest(lateApproval("seen-receipt")))
        await until("the first approval is on screen") { session.pendingApprovals.count == 1 }
        let submissions = h.host.test_runtimeScope.submissions
        let command = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(session.activeAgentSessionID)))
        let attempt = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(submissions.programmaticTarget(command)),
            inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "sent"
        )
        guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
            return XCTFail("Expected claim")
        }
        await controller.emit(.approvalRequest(lateApproval("unseen-receipt")))
        await until("the second approval is pending") { session.pendingApprovals.count == 2 }

        XCTAssertTrue(queueProductionClaudeSteer("sent", in: session, harness: h))
        XCTAssertEqual(
            session.pendingClaudeSteeringInstructions.last?.approvalsWhenQueued, [.claudeControl("seen-receipt")]
        )

        _ = submissions.release(claim)
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    /// The run may not have read the approval yet. The steer must wait for it, not retry in a loop.
    func testSteerWaitsWithoutRetryingForAnApprovalStillInTheStream() async throws {
        for autoApproved in [false, true] {
            let label = "auto-approved: \(autoApproved)"
            let (h, session, controller, service) = try await startRunWithAnEarlySteer()
            await controller.setAutoApproves(autoApproved)
            let stream = try XCTUnwrap(h.host.test_runtimeHost.claudeCoordinator.controllerListeners[session.tabID]?.subscription)
            stream.beginInputHandoff()
            let approval = lateApproval("unread-receipt")
            await controller.emit(.approvalRequest(approval))
            await until("the approval is in the stream") { stream.pendingApprovalIDs == ["unread-receipt"] }

            session.isMCPInstructionDispatchInProgress = false
            let flush = try await startFlushUntilTheSteerIsHeld(session: session, service: service)
            var retries = 0
            let changes = session.monitorObservationSignal.sink { _ in
                if session.pendingClaudeSteeringInstructions.isEmpty { retries += 1 }
            }
            for _ in 0 ..< 500 {
                await Task.yield()
            }
            changes.cancel()
            XCTAssertEqual(retries, 0, label)
            let sentWhileHeld = await controller.sentCount
            XCTAssertEqual(sentWhileHeld, 1, "Only the first message has gone out; \(label)")

            stream.endInputHandoff()
            if !autoApproved {
                await until("the approval is on screen") { session.pendingApproval?.id == approval.id }
                let command = try XCTUnwrap(h.host.test_runtimeHost.w25RuntimeCommandSync(sessionID: XCTUnwrap(session.activeAgentSessionID)))
                let interactions = try XCTUnwrap(h.host.test_interactions)
                XCTAssertTrue(interactions.submitApprovalDecision(
                    command: command, requestID: approval.id, decision: .accept
                ))
            }
            await flush.task.value

            let messages = await controller.sentMessages
            XCTAssertEqual(messages.count { $0.contains("early steer") }, 1, label)
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testStartThatBecomesASteerKeepsAnApprovalThatAppearedDuringAdoption() async throws {
        let (h, session, controller, _) = try await spyFixture(mcp: true)
        let service = await h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let gate = Gate()
        h.host.test_mcp.test_afterEpochBegan = { await gate.wait() }
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: UUID()))
        await until("adoption is held") { gate.isWaiting }
        let row = AgentChatItem.user("typed while idle", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let start = Task {
            await h.host.startAgentRun(
                tabID: session.tabID, initialMessage: row.text,
                directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id)
            )
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        let approval = lateApproval("adoption-receipt")
        session.enqueuePendingApproval(approval)
        // Keep the flush back until the test starts it.
        session.isMCPInstructionDispatchInProgress = true
        gate.open()
        _ = await start.value
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.map(\.draftText), [row.text])
        XCTAssertEqual(session.pendingApprovals, [approval], "it is on screen when the start becomes a steer")

        session.isMCPInstructionDispatchInProgress = false
        let flush = try await startFlushUntilTheSteerIsHeld(session: session, service: service)
        XCTAssertEqual(session.pendingApprovals, [approval])
        let responses = await controller.permissionResponses
        XCTAssertTrue(responses.isEmpty)
        let calls = await controller.inputBoundaryCalls
        XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") })

        h.host.test_mcp.test_afterEpochBegan = nil
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await flush.task.value
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        if let context = session.mcpControlContext { await AgentRunSessionStore.cleanup(registration: context.registration) }
    }

    func testStopReturnsASteerThatIsWaitingForAnApproval() async throws {
        let (h, session, controller, service) = try await startRunWithAnEarlySteer()
        await controller.emit(.approvalRequest(lateApproval("stopped-receipt")))
        await until("the approval is on screen") { session.pendingApproval != nil }
        session.isMCPInstructionDispatchInProgress = false
        let flush = try await startFlushUntilTheSteerIsHeld(session: session, service: service)

        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await flush.task.value

        let sent = await controller.sentCount
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(session.draftText, "early steer")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testShutdownSavesASteerThatIsWaitingForAnApproval() async throws {
        let (h, session, controller, service) = try await startRunWithAnEarlySteer()
        await controller.emit(.approvalRequest(lateApproval("shutdown-receipt")))
        await until("the approval is on screen") { session.pendingApproval != nil }
        session.isMCPInstructionDispatchInProgress = false
        let flush = try await startFlushUntilTheSteerIsHeld(session: session, service: service)

        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        await flush.task.value

        XCTAssertEqual(session.composerState.recoveredQueue, [.init(text: "early steer", tags: [], workflow: nil)])
        XCTAssertEqual(session.draftText, "", "it is saved in one place only")
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 1, "Only the first message has gone out")
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    /// An approval already on screen when the steer is typed is a deliberate interrupt.
    func testSteerTypedAfterAnApprovalStillCancelsIt() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: false)
        await controller.setTurnInFlight(true)
        await controller.emit(.approvalRequest(lateApproval("seen-receipt")))
        await until("the approval is on screen") { session.pendingApproval != nil }

        XCTAssertTrue(queueProductionClaudeSteer("deliberate steer", in: session, harness: h))
        await until("the steer is sent") { session.claudeAcceptedHostTurnIDs.count == 2 }

        XCTAssertNil(session.pendingApproval)
        let responses = await controller.permissionResponses
        XCTAssertEqual(responses.map(\.id), ["seen-receipt"])
        XCTAssertEqual(responses.map(\.decision), [.cancel])
        let calls = await controller.inputBoundaryCalls
        XCTAssertTrue(calls.contains("interrupt:interrupt"))
        await controller.completeLastTurn(status: .completed)
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesActiveToolTrackingState() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)

        let providerInvocationID = UUID()
        let trackerInvocationID = UUID()
        h.host.test_runtimeHost.claudeCoordinator.handleClaudeProviderRepoPromptToolCall(
            invocationID: providerInvocationID,
            toolName: "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__read_file",
            argsJSON: #"{"path":"a"}"#,
            session: session
        )
        h.host.test_runtimeHost.claudeCoordinator.handleClaudeTrackerToolCall(
            invocationID: trackerInvocationID,
            toolName: "read_file",
            args: ["path": .string("a")],
            session: session
        )
        let toolItemsBeforeSteer = session.items.filter { $0.kind == .toolCall || $0.kind == .toolResult }
        XCTAssertEqual(toolItemsBeforeSteer.count, 1)
        XCTAssertEqual(toolItemsBeforeSteer.first?.toolInvocationID, providerInvocationID)

        XCTAssertTrue(queueProductionClaudeSteer("coop during active tool", in: session, harness: h))
        await until("cooperative steer is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }

        // Because cooperative steering skips handler.resetTurnState, the tracker-to-provider
        // invocation mapping survives and updates the existing tool item in place.
        h.host.test_runtimeHost.claudeCoordinator.handleClaudeTrackerToolResult(
            invocationID: trackerInvocationID,
            toolName: "read_file",
            args: nil,
            resultJSON: "{\"ok\":true}",
            isError: false,
            session: session
        )
        let toolItemsAfterResult = session.items.filter { $0.kind == .toolCall || $0.kind == .toolResult }
        XCTAssertEqual(toolItemsAfterResult.count, 1, "Active tool tracking must update the existing correlated tool card without duplicating")
        XCTAssertEqual(toolItemsAfterResult.first?.kind, .toolResult)
        XCTAssertEqual(toolItemsAfterResult.first?.toolInvocationID, providerInvocationID)

        let expectedIDs = Array(session.claudeExpectedTurnIDs)
        XCTAssertTrue(expectedIDs.contains(hostA))
        await controller.emit(.turnsCompleted(turnIDs: expectedIDs, status: .completed))
        await until("run completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesLiveProviderOwnedSuccessor() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let providerU = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerU))
        await until("provider successor U is tracked") {
            session.claudeLiveSuccessorTurnIDs.contains(providerU)
        }

        XCTAssertTrue(queueProductionClaudeSteer("coop B with live U", in: session, harness: h))
        await until("cooperative B registers") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }
        XCTAssertTrue(session.claudeLiveSuccessorTurnIDs.contains(providerU), "Cooperative B registration must not wipe live provider successor U")

        let hostB = try XCTUnwrap(session.claudeAcceptedHostTurnIDs.subtracting([hostA]).first)
        await controller.emit(.turnsCompleted(turnIDs: [hostA, hostB], status: .completed))
        await until("A and B settle while U remains live") {
            !session.claudeExpectedTurnIDs.contains(hostA) && !session.claudeExpectedTurnIDs.contains(hostB)
        }
        XCTAssertTrue(session.runState.isActive, "Run must wait for live provider successor U")

        await controller.emit(.turnsCompleted(turnIDs: [providerU], status: .completed))
        await until("run settles once U completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testExplicitStopOverridesCooperativeHoldsAndInterruptsRetires() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let writeGate = Gate()
        await controller.setSendSuspension { await writeGate.wait() }

        XCTAssertTrue(queueProductionClaudeSteer("coop B before stop", in: session, harness: h))
        await until("B is held") { writeGate.isWaiting }
        XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds())

        await h.host.cancelAgentRun(tabID: session.tabID, completion: .terminalTeardownCompleted)
        writeGate.open()

        XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds(), "Explicit Stop must clear cooperative holds")
        XCTAssertEqual(session.runState, .cancelled)
        let calls = await controller.inputBoundaryCalls
        XCTAssertTrue(calls.contains { $0.hasPrefix("interrupt:") }, "Explicit Stop must still interrupt")
        let shutdowns = await controller.shutdownCount
        XCTAssertGreaterThanOrEqual(shutdowns, 1, "Explicit Stop must retire the controller")
    }

    func testUnsupportedCLIRetainsLegacyInterruptAndResend() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: false)
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(hostA)

        XCTAssertTrue(queueProductionClaudeSteer("legacy B", in: session, harness: h))
        XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds(), "Legacy steering must not acquire cooperative holds")
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(hostA), "Legacy steering must claim superseding protection")

        await until("legacy B is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }
        let calls = await controller.inputBoundaryCalls
        XCTAssertTrue(calls.contains("interrupt:interrupt"), "Unsupported CLI must retain interrupt-and-resend")
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .standard])

        await controller.completeLastTurn(status: .completed)
        await until("legacy run completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStaleCooperativeControllerIsDefinitiveZeroWriteRefusalWithoutInterruptFallback() async throws {
        for replaceControllerInstance in [false, true] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)

            // Queue cooperative B while capability is advertised, then either revoke capability
            // on the same controller or replace the controller instance before write.
            session.isMCPInstructionDispatchInProgress = true
            XCTAssertTrue(queueProductionClaudeSteer("stale coop B", in: session, harness: h))
            var replacementController: MonitorFakeNativeController?
            if replaceControllerInstance {
                let replacement = MonitorFakeNativeController()
                await replacement.setSupportsCooperativeSteering(true)
                session.claudeController = replacement
                replacementController = replacement
            } else {
                await controller.setSupportsCooperativeSteering(false)
            }
            session.isMCPInstructionDispatchInProgress = false
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)

            await until("stale cooperative refusal releases hold and restores draft") {
                !session.hasActiveClaudeCooperativeSettlementHolds()
                    && session.pendingClaudeSteeringInstructions.isEmpty
                    && session.claudeSteeringFlushTask == nil
            }
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Stale cooperative selection must perform zero writes on original controller")
            let calls = await controller.inputBoundaryCalls
            XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, "Zero-write refusal must never fall back to interrupt")
            if let replacementController {
                let replacementSentCount = await replacementController.sentCount
                XCTAssertEqual(replacementSentCount, 0, "Stale cooperative selection must perform zero writes on replacement controller")
                let replacementCalls = await replacementController.inputBoundaryCalls
                XCTAssertFalse(replacementCalls.contains { $0.hasPrefix("interrupt:") }, "Replacement controller must not be interrupted")
                session.claudeController = controller
            }

            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
            await until("A still settles cleanly") { session.runState == .completed && session.agentTask == nil }
            await h.host.test_runtimeHost.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testUncertainCooperativeWriteFailsClosedWithoutInterruptFallback() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        await controller.setFailSendAfterRecord(true)

        XCTAssertTrue(queueProductionClaudeSteer("uncertain coop B", in: session, harness: h))
        await until("uncertain write fails closed and retires session") {
            session.runState == .failed && session.agentTask == nil
        }
        try await AsyncTestWait.waitUntil("retired controller cleanup finishes", timeout: 2) {
            await controller.shutdownCount >= 1
        }
        await h.host.test_runtimeHost.claudeCoordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)

        XCTAssertFalse(session.draftText.contains("uncertain coop B"))
        XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text == "uncertain coop B" }), 1)
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Uncertain cooperative write must never auto-resend or fall back to a standard send")
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
        let calls = await controller.inputBoundaryCalls
        let preCooperativeCalls = calls.prefix(while: { $0 != "send:cooperative" })
        XCTAssertFalse(preCooperativeCalls.contains { $0.hasPrefix("interrupt:") }, "Cooperative send must not interrupt before attempting write")
        let shutdowns = await controller.shutdownCount
        XCTAssertGreaterThanOrEqual(shutdowns, 1, "Uncertain write must retire and shut down the controller")
    }
}
