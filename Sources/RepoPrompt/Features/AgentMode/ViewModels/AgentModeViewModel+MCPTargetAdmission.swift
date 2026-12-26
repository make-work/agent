import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    enum MCPSessionTargetPurpose {
        case controlActivation
        case remoteCommand
    }

    func mcpResolveOrCreateSessionTarget(
        tabID: UUID?,
        sessionID: UUID?,
        createIfNeeded: Bool,
        sessionName: String?,
        parentSessionID: UUID? = nil,
        inheritWorktreeBindings: Bool = false,
        expectedWorkspaceID: UUID? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled,
        purpose: MCPSessionTargetPurpose = .controlActivation
    ) async throws -> MCPSessionTarget {
        if isAwaitingWorkspaceAdoption, await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: expectedWorkspaceID) {
            try Task.checkCancellation()
            throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
        }
        let activation = sessionIndexStore.latestSessionIndexOwner
        let host = runtimeHost
        let selector = try await normalizeMCPSessionSelector(
            tabID: tabID,
            sessionID: sessionID,
            createIfNeeded: createIfNeeded,
            expectedWorkspaceID: expectedWorkspaceID
        )
        if creationKind.retainsPublishedSession {
            guard parentSessionID == nil, !inheritWorktreeBindings, case .fresh = selector else {
                throw MCPError.invalidParams("An oversight lane must be a new top-level session.")
            }
        }
        let discardAuthorityID = UUID()
        var reservedSessionID: UUID?
        var publishedLaneTarget: MCPSessionTarget?
        do {
            if let intendedSessionID = selector.intendedSessionID {
                guard let reservationWorkspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
                    throw MCPError.internalError("Workspace unavailable during Agent session reservation.")
                }
                try await establishMCPSessionTargetDiscardAuthority(
                    discardAuthorityID,
                    sessionID: intendedSessionID,
                    workspaceID: reservationWorkspaceID
                )
                reservedSessionID = intendedSessionID
                // A published replica is not another payload owner. Preserve the provisional
                // reservation refusal above, then reject before local hydration can create a copy.
                try await requireLocalMCPRuntimeWriter(sessionID: intendedSessionID, expectedWorkspaceID: reservationWorkspaceID)
            }
            triggerPendingMCPSessionTargetDiscardRetries()
            guard sessionIndexStore.latestSessionIndexOwner == activation, runtimeHost === host else {
                throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
            }
            try await revalidateNormalizedMCPSessionSelector(
                selector,
                expectedWorkspaceID: expectedWorkspaceID
            )
            let target = try await mcpResolveOrCreateSessionTargetWithoutDiscardFence(
                selector: selector,
                discardAuthorityID: discardAuthorityID,
                createIfNeeded: createIfNeeded,
                sessionName: sessionName,
                parentSessionID: parentSessionID,
                inheritWorktreeBindings: inheritWorktreeBindings,
                expectedWorkspaceID: expectedWorkspaceID,
                creationKind: creationKind,
                purpose: purpose
            )
            if creationKind.retainsPublishedSession {
                publishedLaneTarget = target
            }
            guard let resolvedSessionID = target.sessionID else { return target }
            guard target.recoveryClaim != nil else {
                if reservedSessionID != nil {
                    try requireSettledClaimlessMCPSessionTarget(
                        target,
                        discardAuthorityID: discardAuthorityID
                    )
                    releaseMCPSessionTargetDiscardAuthority(
                        discardAuthorityID,
                        sessionID: resolvedSessionID
                    )
                    reservedSessionID = nil
                }
                return target
            }
            guard mcpSessionTargetDiscardAuthorityBySessionID[resolvedSessionID]?.authorityID == discardAuthorityID else {
                throw MCPError.invalidParams(
                    "The Agent session target was superseded before provider dispatch."
                )
            }
            let provisionalTarget = target.withDiscardAuthorityID(discardAuthorityID)
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            guard outstandingProvisionalMCPSessionTargetMatches(provisionalTarget) else {
                throw MCPError.invalidParams(
                    "The Agent session recovery claim changed before provider dispatch."
                )
            }
            return provisionalTarget
        } catch {
            let propagatedError: Error
            if creationKind.retainsPublishedSession,
               let publishedLaneTarget,
               let sessionID = publishedLaneTarget.sessionID
               ?? publishedLaneTarget.recoveryClaim?.identity.sessionID
            {
                mcpAcceptSessionTarget(publishedLaneTarget)
                propagatedError = AgentSessionLanePublishedFailure(
                    sessionID: sessionID, tabID: publishedLaneTarget.tabID
                )
            } else {
                propagatedError = error
            }
            if let reservedSessionID {
                let recoveryRetainsAuthority = await host.w25_hasRetainedProvisionalRecoveryAuthority(
                    sessionID: reservedSessionID,
                    discardAuthorityID: discardAuthorityID
                )
                if !recoveryRetainsAuthority {
                    releaseMCPSessionTargetDiscardAuthority(
                        discardAuthorityID,
                        sessionID: reservedSessionID
                    )
                }
            }
            throw propagatedError
        }
    }

    private func normalizeMCPSessionSelector(
        tabID: UUID?,
        sessionID: UUID?,
        createIfNeeded: Bool,
        expectedWorkspaceID: UUID?
    ) async throws -> NormalizedMCPSessionSelector {
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed before the Agent session target was resolved."
            )
        }
        if let tabID {
            guard let workspaceManager,
                  let workspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  let tab = workspaceManager.workspaces.first(where: { $0.id == workspaceID })?
                  .composeTabs.first(where: { $0.id == tabID })
            else {
                throw MCPError.invalidParams("Tab '\(tabID.uuidString)' was not found in the expected workspace.")
            }
            let liveSessionID = await runtimeHost.w25_activeAgentSessionID(forTabID: tabID)
            if let liveSessionID,
               let durableSessionID = tab.activeAgentSessionID,
               liveSessionID != durableSessionID
            {
                throw ambiguousAgentSessionError()
            }
            let boundSessionID = tab.activeAgentSessionID ?? liveSessionID
            if let sessionID {
                guard boundSessionID == sessionID else {
                    throw MCPError.invalidParams(
                        "The supplied tab and Agent session do not identify the same durable target."
                    )
                }
                return .exact(tabID: tabID, sessionID: sessionID)
            }
            if let boundSessionID {
                return .tab(tabID: tabID, sessionID: boundSessionID, creation: nil)
            }
            let creation = createIfNeeded ? await runtimeHost.w25_makeCreationClaim(workspaceID: workspaceID) : nil
            return .tab(tabID: tabID, sessionID: creation?.sessionID, creation: creation)
        }
        if let sessionID {
            return .session(sessionID)
        }
        guard createIfNeeded else {
            throw MCPError.invalidParams("No target agent session was specified.")
        }
        guard let workspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
            throw MCPError.invalidParams("Workspace unavailable during Agent session creation.")
        }
        return await .fresh(runtimeHost.w25_makeCreationClaim(workspaceID: workspaceID))
    }

    private func revalidateNormalizedMCPSessionSelector(
        _ selector: NormalizedMCPSessionSelector,
        expectedWorkspaceID: UUID?
    ) async throws {
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed after the Agent session selector was frozen."
            )
        }
        switch selector {
        case let .exact(tabID, sessionID), let .tab(tabID, sessionID?, nil):
            try await requireFrozenMCPSessionBinding(
                tabID: tabID,
                sessionID: sessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                requiresHydratedRuntime: false
            )
        case let .tab(tabID, _, .some(_)):
            guard let workspaceManager,
                  let workspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  workspaceManager.workspaces.first(where: { $0.id == workspaceID })?
                  .composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID == nil,
                  await runtimeHost.w25_activeAgentSessionID(forTabID: tabID) == nil
            else {
                throw MCPError.invalidParams(
                    "The target tab changed after the Agent session selector was frozen."
                )
            }
        case .session, .fresh, .tab:
            break
        }
    }

    private func requireFrozenMCPSessionBinding(
        tabID: UUID,
        sessionID: UUID,
        expectedWorkspaceID: UUID?,
        requiresHydratedRuntime: Bool
    ) async throws {
        guard let workspaceManager,
              let workspaceID = workspaceManager.agentSessionLifecycleWorkspaceID(tabID: tabID, sessionID: sessionID),
              expectedWorkspaceID.map({ $0 == workspaceID }) ?? true
        else {
            throw MCPError.invalidParams(
                "The requested tab and Agent session binding changed after its selector was frozen."
            )
        }
        switch persistentBindingResolution(for: sessionID, includeIndexFallback: false) {
        case let .unique(authoritativeTabID) where authoritativeTabID == tabID:
            break
        case .ambiguous:
            throw ambiguousAgentSessionError()
        case .unique, .notFound:
            throw MCPError.invalidParams(
                "The requested tab and Agent session binding changed after its selector was frozen."
            )
        }
        try await runtimeHost.w25_requireFrozenMCPSessionRuntime(
            tabID: tabID,
            sessionID: sessionID,
            requiresHydratedRuntime: requiresHydratedRuntime
        )
    }

    private func mcpResolveOrCreateSessionTargetWithoutDiscardFence(
        selector: NormalizedMCPSessionSelector,
        discardAuthorityID: UUID,
        createIfNeeded: Bool,
        sessionName: String?,
        parentSessionID: UUID?,
        inheritWorktreeBindings: Bool,
        expectedWorkspaceID: UUID?,
        creationKind: MCPSessionCreationKind,
        purpose: MCPSessionTargetPurpose
    ) async throws -> MCPSessionTarget {
        guard !isAwaitingWorkspaceAdoption else {
            throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
        }
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed before the Agent session target was resolved."
            )
        }
        switch selector {
        case let .exact(tabID, sessionID):
            return try await mcpExistingSessionTarget(
                tabID: tabID,
                sessionID: sessionID,
                parentSessionID: parentSessionID,
                inheritWorktreeBindings: inheritWorktreeBindings,
                expectedWorkspaceID: expectedWorkspaceID,
                discardAuthorityID: discardAuthorityID,
                purpose: purpose
            )

        case let .session(sessionID):
            let discardRestoreIndexEntry = ownerValidatedSessionIndex[sessionID]
            let indexedParentSessionID = ownerValidatedSessionIndex[sessionID]?.parentSessionID
            let existingTabID: UUID? = switch persistentBindingResolution(
                for: sessionID,
                includeIndexFallback: false
            ) {
            case let .unique(tabID): tabID
            case .notFound: nil
            case .ambiguous: throw ambiguousAgentSessionError()
            }
            if let existingTabID {
                return try await mcpExistingSessionTarget(
                    tabID: existingTabID,
                    sessionID: sessionID,
                    parentSessionID: indexedParentSessionID ?? parentSessionID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    expectedWorkspaceID: expectedWorkspaceID,
                    discardAuthorityID: discardAuthorityID,
                    purpose: purpose
                )
            }
            guard createIfNeeded else {
                throw MCPError.invalidParams("The requested agent session is not currently available.")
            }
            let effectiveParentSessionID = indexedParentSessionID ?? parentSessionID
            let parentWasLocallyRepresentedAtAdmissionStart = effectiveParentSessionID.map {
                sessionTreeNodes()[$0] != nil
            } ?? false
            let creation = try await mcpCreateBackgroundSessionTab(
                name: sessionName,
                sessionID: sessionID,
                parentSessionID: effectiveParentSessionID,
                expectedWorkspaceID: expectedWorkspaceID
            )
            let createdTabID = creation.tabID
            defer { provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID) }
            // Durable publication transfers cleanup ownership to the claim before any later work can suspend or fail.
            var provisionalTarget = MCPSessionTarget(
                tabID: createdTabID,
                sessionID: sessionID,
                origin: .createdForSessionResume,
                recoveryClaim: creation.recoveryClaim,
                discardAuthorityID: discardAuthorityID,
                discardRestoreIndexEntry: discardRestoreIndexEntry
            )
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                #if DEBUG
                    await test_afterDurableChildTabCreation?()
                #endif
                let hydrated = await ensureSessionReady(tabID: createdTabID)
                await loadSessionFromDisk(for: hydrated)
                try await runtimeHost.w25_verifyHydratedResumedSession(
                    tabID: createdTabID,
                    expectedSessionObjectID: ObjectIdentifier(hydrated),
                    expectedSessionID: sessionID
                )
                provisionalTarget = MCPSessionTarget(
                    tabID: createdTabID,
                    sessionID: sessionID,
                    origin: .createdForSessionResume,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: createdTabID,
                        expectedSessionID: sessionID
                    ),
                    recoveryClaim: creation.recoveryClaim,
                    discardAuthorityID: discardAuthorityID,
                    discardRestoreIndexEntry: discardRestoreIndexEntry
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                try Task.checkCancellation()
                try requireSpawnAdmissionStillCurrent(
                    childTabID: createdTabID,
                    parentSessionID: effectiveParentSessionID,
                    parentWasLocallyRepresentedAtAdmissionStart: parentWasLocallyRepresentedAtAdmissionStart
                )
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                if purpose == .controlActivation {
                    await applySpawnParentSessionID(
                        effectiveParentSessionID,
                        tabID: createdTabID,
                        inheritWorktreeBindings: inheritWorktreeBindings
                    )
                }
                return provisionalTarget
            } catch {
                _ = await mcpDiscardSessionTarget(provisionalTarget)
                throw error
            }

        case let .tab(tabID, resolvedSessionID, creation):
            let createsBinding = creation != nil
            guard let workspaceManager,
                  let expectedWorkspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  workspaceManager.workspaces.first(where: {
                      $0.id == expectedWorkspaceID
                  })?.composeTabs.contains(where: { $0.id == tabID }) == true
            else {
                throw MCPError.invalidParams("Tab '\(tabID.uuidString)' was not found in the expected workspace.")
            }
            if let resolvedSessionID, !createsBinding {
                return try await mcpExistingSessionTarget(
                    tabID: tabID,
                    sessionID: resolvedSessionID,
                    parentSessionID: parentSessionID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    expectedWorkspaceID: expectedWorkspaceID,
                    discardAuthorityID: discardAuthorityID,
                    purpose: purpose
                )
            }
            guard createsBinding, createIfNeeded, let intendedSessionID = resolvedSessionID else {
                let hydrated = await ensureSessionReady(tabID: tabID)
                #if DEBUG
                    await test_afterExplicitTabSessionReady?()
                #endif
                guard workspaceManager.activeAgentSessionID(
                    forTabID: tabID,
                    inWorkspaceID: expectedWorkspaceID
                ) == nil,
                    await runtimeHost.w25_verifyExplicitTabUnbound(
                        tabID: tabID,
                        expectedSessionObjectID: ObjectIdentifier(hydrated)
                    )
                else {
                    throw MCPError.invalidParams(
                        "The target tab acquired an Agent session while its selector was being resolved."
                    )
                }
                return .init(tabID: tabID, sessionID: nil, origin: .existingTab)
            }
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: expectedWorkspaceID,
                tabID: tabID,
                sessionID: intendedSessionID,
                replacementTabID: UUID()
            )
            let claim = AgentProvisionalAdmissionClaim(identity: identity)
            let initialCreationHandle = await runtimeHost.w25_creationHandle(for: creation)
            var provisionalTarget = MCPSessionTarget(
                tabID: tabID,
                sessionID: intendedSessionID,
                origin: .existingTab,
                recoveryClaim: claim,
                discardAuthorityID: discardAuthorityID,
                creationHandle: initialCreationHandle
            )
            await runtimeHost.w25_retainExistingTabBinding(claim: claim)
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                let hydrated = await ensureSessionReady(tabID: tabID)
                #if DEBUG
                    await test_afterExplicitTabSessionReady?()
                #endif
                try Task.checkCancellation()
                let boundSessionID = try await durablyEnsureSessionBoundToTab(
                    tabID: tabID,
                    session: hydrated,
                    recoveryClaim: claim,
                    intendedSessionID: intendedSessionID,
                    expectedWorkspaceID: expectedWorkspaceID,
                    freshCreation: creation
                )
                guard boundSessionID == intendedSessionID else {
                    throw MCPError.invalidParams("The target tab could not be bound to the intended Agent session.")
                }
                let boundCreationHandle = try await runtimeHost.w25_verifyExplicitTabBound(
                    tabID: tabID,
                    expectedSessionObjectID: ObjectIdentifier(hydrated),
                    intendedSessionID: intendedSessionID,
                    creation: creation
                )
                provisionalTarget = MCPSessionTarget(
                    tabID: tabID,
                    sessionID: intendedSessionID,
                    origin: .existingTab,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: tabID,
                        expectedSessionID: intendedSessionID
                    ),
                    recoveryClaim: claim,
                    discardAuthorityID: discardAuthorityID,
                    creationHandle: boundCreationHandle
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                #if DEBUG
                    await test_afterDurableExplicitTabSessionBinding?()
                #endif
                try Task.checkCancellation()
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                if let trimmedSessionName = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmedSessionName.isEmpty,
                   let promptManager,
                   let workspace = workspaceManager.activeWorkspace, workspace.id == expectedWorkspaceID,
                   let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
                   tab.activeAgentSessionID == intendedSessionID, tab.hasDefaultName
                {
                    let name = AgentSession.validatedName(trimmedSessionName)
                    await runtimeHost.w25_retainProvisionalRename(
                        claim: claim,
                        applied: name,
                        original: tab.name
                    )
                    promptManager.renameComposeTab(tabID, to: name)
                }
                if parentSessionID != nil {
                    await applySpawnParentSessionID(
                        parentSessionID,
                        tabID: tabID,
                        inheritWorktreeBindings: inheritWorktreeBindings,
                        creationHandle: provisionalTarget.creationHandle
                    )
                }
                return provisionalTarget
            } catch {
                let handleToFail: AgentSessionCreationHandle? = if let existing = provisionalTarget.creationHandle {
                    existing
                } else {
                    await runtimeHost.w25_creationHandle(for: creation)
                }
                failSessionCreation(handleToFail, message: "Session creation did not finish: \(error.localizedDescription)")
                _ = await mcpDiscardSessionTarget(provisionalTarget)
                throw error
            }

        case let .fresh(freshCreation):
            let intendedSessionID = freshCreation.sessionID
            guard createIfNeeded else {
                throw MCPError.invalidParams("No target agent session was specified.")
            }
            let parentWasLocallyRepresentedAtAdmissionStart = parentSessionID.map {
                sessionTreeNodes()[$0] != nil
            } ?? false
            let creation = try await mcpCreateBackgroundSessionTab(
                name: sessionName,
                sessionID: intendedSessionID,
                parentSessionID: parentSessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                freshCreation: freshCreation,
                creationKind: creationKind
            )
            let createdTabID = creation.tabID
            defer { provisionalParentSessionIDBySessionID.removeValue(forKey: intendedSessionID) }
            // Capture the published writer now, before a cancellable hydration wait. Recovery
            // must remove this incarnation and its artifacts, never a replacement binding.
            let publishedFreshSession = creation.freshSession
            let publishedLifecycleIdentity: AgentSessionLifecycleAuthority.Identity? = publishedFreshSession.flatMap { handle in
                guard freshSessionCreationIsCurrent(handle) else { return nil }
                return agentSessionLifecycleIdentity(tabID: createdTabID, expectedSessionID: intendedSessionID)
            }
            var provisionalTarget = MCPSessionTarget(
                tabID: createdTabID,
                sessionID: intendedSessionID,
                origin: .createdNewTab,
                lifecycleIdentity: publishedLifecycleIdentity,
                recoveryClaim: creation.recoveryClaim,
                discardAuthorityID: discardAuthorityID,
                creationHandle: publishedFreshSession
            )
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                #if DEBUG
                    await test_afterDurableChildTabCreation?()
                #endif
                try Task.checkCancellation()
                guard let publishedFreshSession, freshSessionCreationIsCurrent(publishedFreshSession) else {
                    throw MCPError.invalidParams("The fresh Agent session binding changed during creation.")
                }
                let hydrated = await ensureSessionReady(tabID: createdTabID)
                try Task.checkCancellation()
                guard hydrated === publishedFreshSession.session,
                      freshSessionCreationIsCurrent(publishedFreshSession)
                else { throw MCPError.invalidParams("The fresh Agent session binding changed during hydration.") }
                await runtimeHost.w25_recordFreshCreationProvenance(
                    tabID: createdTabID,
                    expectedSessionObjectID: ObjectIdentifier(hydrated),
                    creationKind: creationKind,
                    parentSessionID: parentSessionID
                )
                provisionalTarget = MCPSessionTarget(
                    tabID: createdTabID,
                    sessionID: intendedSessionID,
                    origin: .createdNewTab,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: createdTabID,
                        expectedSessionID: intendedSessionID
                    ),
                    recoveryClaim: creation.recoveryClaim,
                    discardAuthorityID: discardAuthorityID,
                    creationHandle: creation.freshSession
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                try Task.checkCancellation()
                try requireSpawnAdmissionStillCurrent(
                    childTabID: createdTabID,
                    parentSessionID: parentSessionID,
                    parentWasLocallyRepresentedAtAdmissionStart: parentWasLocallyRepresentedAtAdmissionStart
                )
                try await runtimeHost.w25_verifyLiveSessionID(
                    tabID: createdTabID,
                    expectedSessionObjectID: ObjectIdentifier(hydrated),
                    expectedSessionID: intendedSessionID,
                    failureMessage: "The new tab could not be bound to an agent session."
                )
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                await applySpawnParentSessionID(
                    parentSessionID,
                    tabID: createdTabID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    creationHandle: provisionalTarget.creationHandle
                )
                return provisionalTarget
            } catch {
                failSessionCreation(provisionalTarget.creationHandle, message: "Session creation did not finish: \(error.localizedDescription)")
                if creationKind.retainsPublishedSession {
                    // A published lane remains an ordinary session even when hydration loses its
                    // exact binding; never route it through MCP's destructive discard recovery.
                    mcpAcceptSessionTarget(provisionalTarget)
                    throw AgentSessionLanePublishedFailure(
                        sessionID: intendedSessionID, tabID: createdTabID
                    )
                } else {
                    _ = await mcpDiscardSessionTarget(provisionalTarget)
                }
                throw error
            }
        }
    }

    private func mcpExistingSessionTarget(
        tabID: UUID,
        sessionID: UUID,
        parentSessionID: UUID?,
        inheritWorktreeBindings: Bool,
        expectedWorkspaceID: UUID?,
        discardAuthorityID: UUID,
        purpose: MCPSessionTargetPurpose
    ) async throws -> MCPSessionTarget {
        try await requireFrozenMCPSessionBinding(
            tabID: tabID,
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID,
            requiresHydratedRuntime: false
        )
        let admittedWindow = WindowStatesManager.shared.window(withID: windowID)
        // Remote commands use the existing session writer. Only an ownership transfer needs the link fence.
        let residentActivationTarget: MCPResidentTarget? = if purpose == .controlActivation {
            try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
        } else {
            nil
        }
        try await requireLocalMCPRuntimeWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
        let hydrated = await ensureSessionReady(tabID: tabID)
        #if DEBUG
            await test_afterExplicitTabSessionReady?()
        #endif
        try Task.checkCancellation()
        try await requireLocalMCPRuntimeWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
        try await requireFrozenMCPSessionBinding(
            tabID: tabID,
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID,
            requiresHydratedRuntime: true
        )
        let liveParentSessionID = try await runtimeHost.w25_verifyExistingSessionRuntime(
            tabID: tabID,
            expectedSessionObjectID: ObjectIdentifier(hydrated),
            expectedSessionID: sessionID
        )
        if purpose == .controlActivation {
            let hydratedActivationTarget: MCPResidentTarget? = if let residentActivationTarget {
                residentActivationTarget
            } else {
                try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
            }
            try await mcpRequireActivationOwnerFence(hydratedActivationTarget, session: hydrated)
        }
        let resolvedSessionID = sessionID
        let target = MCPSessionTarget(
            tabID: tabID,
            sessionID: resolvedSessionID,
            origin: .existingSession,
            lifecycleIdentity: agentSessionLifecycleIdentity(
                tabID: tabID,
                expectedSessionID: resolvedSessionID
            )
        )
        guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID else {
            throw MCPError.invalidParams("The Agent session target authority changed during resolution.")
        }
        guard let lifecycleIdentity = target.lifecycleIdentity else {
            throw MCPError.invalidParams(
                "The Agent session did not retain a durable lifecycle identity."
            )
        }
        _ = try requireCurrentAgentSessionLifecycleTarget(
            .init(tabID: target.tabID, identity: lifecycleIdentity),
            intent: .providerStart
        )
        if purpose == .controlActivation {
            let indexedParentSessionID = ownerValidatedSessionIndex[resolvedSessionID]?.parentSessionID
            await applySpawnParentSessionID(
                liveParentSessionID ?? indexedParentSessionID ?? parentSessionID,
                tabID: tabID,
                inheritWorktreeBindings: inheritWorktreeBindings
            )
        }
        return target
    }

    private func requireSpawnAdmissionStillCurrent(
        childTabID: UUID,
        parentSessionID: UUID?,
        parentWasLocallyRepresentedAtAdmissionStart: Bool
    ) throws {
        guard workspaceManager?.composeTab(with: childTabID) != nil else {
            throw MCPError.invalidParams("The new child Agent session was removed before admission completed.")
        }
        if parentWasLocallyRepresentedAtAdmissionStart,
           let parentSessionID,
           sessionTreeNodes()[parentSessionID] == nil
        {
            throw MCPError.invalidParams("The parent Agent session was removed before child admission completed.")
        }
    }

    private struct BackgroundSessionTabCreation {
        let tabID: UUID
        let recoveryClaim: AgentProvisionalAdmissionClaim
        let freshSession: FreshSessionCreation?
    }

    private func mcpCreateBackgroundSessionTab(
        name: String?,
        sessionID: UUID,
        parentSessionID: UUID?,
        expectedWorkspaceID: UUID?,
        freshCreation: AgentSessionCreationClaim? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled
    ) async throws -> BackgroundSessionTabCreation {
        guard promptManager != nil else {
            throw MCPError.internalError("Prompt manager unavailable.")
        }
        if let parentSessionID, parentSessionID != sessionID {
            provisionalParentSessionIDBySessionID[sessionID] = parentSessionID
        }
        do {
            return try await createBackgroundSessionTab(
                name: name,
                sessionID: sessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                freshCreation: freshCreation,
                creationKind: creationKind
            )
        } catch {
            provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID)
            throw error
        }
    }

    private func retireUnpublishedFreshSessionIfOrphaned(_ creation: FreshSessionCreation?) async {
        guard let creation,
              let info = await runtimeHost.w25_freshCreationTabIDIfCurrent(creation),
              let workspace = workspaceManager?.workspace(withID: info.workspaceID),
              !workspace.composeTabs.contains(where: { $0.id == info.tabID }),
              !workspace.stashedTabs.contains(where: { $0.tab.id == info.tabID })
        else { return }
        if let liveSession = sessions[info.tabID] {
            cancelPersistedLoad(for: liveSession)
        }
        guard await runtimeHost.w25_retireUnpublishedCreation(
            tabID: info.tabID,
            creation: creation,
            transcriptRestoration: transcriptRestoration
        ) else { return }
        removeRuntimeSession(tabID: info.tabID)
        removePendingUIRefresh(for: info.tabID)
    }

    private func createBackgroundSessionTab(
        name: String?,
        sessionID: UUID,
        expectedWorkspaceID: UUID?,
        freshCreation: AgentSessionCreationClaim? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled
    ) async throws -> BackgroundSessionTabCreation {
        guard let promptManager else {
            throw MCPError.internalError("Prompt manager unavailable.")
        }
        guard let expectedWorkspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
            throw MCPError.internalError("Workspace unavailable during Agent session admission.")
        }
        let tentativeIdentity: AgentSessionLifecycleAuthority.Identity? = nil
        await runtimeHost.w25_recordLifecycleEvent(
            authority: sessionLifecycleAuthority,
            event: .init(
                caller: .agentRunStart,
                intent: .createOrContinue,
                phase: .beforeBinding,
                decision: .unchanged,
                identity: tentativeIdentity,
                previousSessionID: nil,
                currentSessionID: sessionID,
                isPinned: false,
                isLive: false,
                isActive: false,
                isProtected: false,
                workspaceSaveResult: "pending",
                reason: "admission_requested"
            )
        )

        var capturedFreshSession: FreshSessionCreation?
        do {
            if case let .oversightLane(_, workflow) = creationKind {
                let routeToolSupport = await runtimeHost.w25_effectiveWorkflowRouteToolSupport()
                try AgentWorkflowAvailability.require(workflow, routeToolSupport: routeToolSupport)
            }
            let admissionResult = try await promptManager.createDurableBackgroundAgentSessionTab(
                name: name,
                sessionID: sessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                lifecycleAuthority: sessionLifecycleAuthority,
                onCreated: { [self] tab in
                    if let freshCreation {
                        capturedFreshSession = await captureFreshSessionCreation(tab: tab, claim: freshCreation)
                        return capturedFreshSession != nil
                    }
                    return true
                }
            )
            switch admissionResult {
            case let .created(createdTab, receipt, recoveryClaim):
                let identity = receipt.outcome.workspaceID.map {
                    AgentSessionLifecycleAuthority.Identity(
                        workspaceID: $0,
                        tabID: createdTab.id,
                        sessionID: sessionID,
                        persistentBindingGeneration: nil,
                        bindingTransitionGeneration: 0
                    )
                }
                await runtimeHost.w25_recordLifecycleEvent(
                    authority: sessionLifecycleAuthority,
                    event: .init(
                        caller: .agentRunStart,
                        intent: .createOrContinue,
                        phase: .bindingPersisted,
                        decision: .admitted,
                        identity: identity,
                        previousSessionID: nil,
                        currentSessionID: sessionID,
                        isPinned: createdTab.isPinned,
                        isLive: false,
                        isActive: false,
                        isProtected: true,
                        workspaceSaveResult: receipt.outcome.diagnosticCategory,
                        reason: "binding_persisted_before_provider"
                    )
                )
                await retireUnpublishedFreshSessionIfOrphaned(capturedFreshSession)
                return BackgroundSessionTabCreation(
                    tabID: createdTab.id,
                    recoveryClaim: recoveryClaim,
                    freshSession: capturedFreshSession
                )
            case let .rejected(receipt, reason), let .recoveryRequired(_, receipt, reason, _):
                let failure = await runtimeHost.w25_makeLaneAdmissionFailure(result: admissionResult)
                let retainedAdmission = failure?.retainedAdmission
                let retainedLifecycleIdentity = retainedAdmission.map {
                    AgentSessionLifecycleAuthority.Identity(
                        workspaceID: $0.identity.workspaceID,
                        tabID: $0.identity.tabID,
                        sessionID: $0.identity.sessionID,
                        persistentBindingGeneration: nil,
                        bindingTransitionGeneration: 0
                    )
                }
                await runtimeHost.w25_recordLifecycleEvent(
                    authority: sessionLifecycleAuthority,
                    event: .init(
                        caller: .agentRunStart,
                        intent: .createOrContinue,
                        phase: .beforeProviderStart,
                        decision: .rejected,
                        identity: retainedLifecycleIdentity ?? tentativeIdentity,
                        previousSessionID: nil,
                        currentSessionID: sessionID,
                        isPinned: false,
                        isLive: false,
                        isActive: false,
                        isProtected: retainedAdmission != nil,
                        workspaceSaveResult: receipt.outcome.diagnosticCategory,
                        reason: reason.rawValue
                    )
                )
                if creationKind.retainsPublishedSession, let failure { throw failure }
                if retainedAdmission != nil, Task.isCancelled {
                    throw CancellationError()
                }
                throw MCPError.internalError(
                    "The Agent session could not be started because its workspace binding was not durably accepted (reason=\(reason.rawValue), save=\(receipt.outcome.diagnosticCategory), category=\(receipt.outcome.normalizedFailureCategory?.rawValue ?? "none")). No provider was started; inspect manage_workspaces {action:\"list\"}, resolve the reported workspace admission failure, and retry only after it changes."
                )
            }
        } catch {
            await retireUnpublishedFreshSessionIfOrphaned(capturedFreshSession)
            throw error
        }
    }

    func mcpCommitOversightLaneFirstSave(
        session: TabSession,
        sessionID: UUID,
        workspaceID: UUID,
        creationHandle: AgentSessionCreationHandle?
    ) async -> Bool {
        guard let creationHandle, creationHandle.session === session,
              creationHandle.bindingToken.bindingIdentity.sessionID == sessionID,
              creationHandle.workspaceID == workspaceID else { return false }
        return await commitConfiguredSessionCreation(handle: creationHandle)
    }

    private func durablyEnsureSessionBoundToTab(
        tabID: UUID,
        session: TabSession,
        recoveryClaim: AgentProvisionalAdmissionClaim,
        intendedSessionID: UUID,
        expectedWorkspaceID: UUID,
        freshCreation: AgentSessionCreationClaim? = nil
    ) async throws -> UUID {
        let sessionObjectID = ObjectIdentifier(session)
        if let existingSessionID = await runtimeHost.w25_activeAgentSessionID(
            forTabID: tabID,
            expectedSessionObjectID: sessionObjectID
        ) {
            guard freshCreation == nil else {
                throw MCPError.invalidParams("The unbound target acquired an Agent session before creation.")
            }
            return existingSessionID
        }
        guard let workspaceManager else {
            throw MCPError.invalidParams("Workspace unavailable during Agent session admission.")
        }
        /// The canonical refresh and save can each replace the carrier set. Match the
        /// physical row, including conflicting stash and same-ID copies, on both sides.
        func ownsTarget(boundTo sessionID: UUID?) async -> Bool {
            let claims = workspaceManager.sessionCarriers(sessionIDs: [intendedSessionID], tabIDs: [tabID])
            guard claims.count == 1, let owner = claims.first,
                  owner.workspaceID == expectedWorkspaceID, owner.stashedTabID == nil,
                  owner.tab.id == tabID, owner.tab.activeAgentSessionID == sessionID,
                  workspaceManager.modelRoutingTab(workspaceID: expectedWorkspaceID, tabID: tabID) != nil
            else { return false }
            return await runtimeHost.w25_sessionMatchesActiveID(
                tabID: tabID,
                expectedSessionObjectID: sessionObjectID,
                expectedSessionID: sessionID
            )
        }
        guard await ownsTarget(boundTo: nil) else {
            throw MCPError.invalidParams(
                "The target tab is not owned by the expected workspace."
            )
        }

        let timing = workspaceManager.makeAgentAdmissionTiming()
        return try await workspaceManager.withAgentSessionAdmission(
            workspaceID: expectedWorkspaceID,
            admissionID: UUID(),
            refreshCanonicalState: true,
            kind: .existingTab,
            classifyError: { $0 is MCPError ? .rejected : .threw },
            timing: timing
        ) {
            guard await ownsTarget(boundTo: nil),
                  let original = workspaceManager.modelRoutingTab(workspaceID: expectedWorkspaceID, tabID: tabID)
            else {
                throw MCPError.invalidParams(
                    "The target tab changed before Agent session admission completed."
                )
            }
            // Capture the refreshed carrier before binding clears its foreground draft marker.
            await runtimeHost.w25_retainExistingTabBinding(
                claim: recoveryClaim,
                wasForegroundDraft: original.isForegroundAgentDraft
            )
            guard let freshCreation, freshCreation.sessionID == intendedSessionID,
                  freshCreation.workspaceID == expectedWorkspaceID,
                  let installedBinding = await installPersistentSessionBinding(
                      sessionID: intendedSessionID,
                      on: session,
                      mutationTarget: .compareAndSet(workspaceID: expectedWorkspaceID),
                      invalidateAsyncWork: true,
                      freshCreation: freshCreation
                  ),
                  let installedTransitionGeneration = await runtimeHost.w25_bindingTransitionGeneration(
                      tabID: tabID,
                      expectedSessionObjectID: sessionObjectID
                  )
            else {
                throw MCPError.invalidParams(
                    "The target tab could not be bound to an agent session."
                )
            }

            var shouldRollback = true
            do {
                try Task.checkCancellation()
                timing.begin(.save)
                timing.recordSaveAttempt()
                let persistence = await workspaceManager.pollAndSaveStateWithOutcomeAsync(
                    workspaceID: expectedWorkspaceID,
                    source: WorkspaceSaveSource("agentSessionLifecycleExistingTabAdmission"),
                    allowRetainedAgentAdmissionRecoveryRetry: false,
                    publishWorkingCapture: false
                )
                timing.end()
                #if DEBUG
                    await test_afterProvisionalExistingTabBindingInstalled?()
                #endif
                try Task.checkCancellation()
                let ownsBoundTarget = await ownsTarget(boundTo: installedBinding.sessionID)
                let runtimeBindingCurrent = await runtimeHost.w25_verifyProvisionalBindingStillCurrent(
                    tabID: tabID,
                    expectedSessionObjectID: sessionObjectID,
                    installedBinding: installedBinding,
                    transitionGeneration: installedTransitionGeneration,
                    freshCreation: freshCreation
                )
                let bindingStillCurrent = ownsBoundTarget && runtimeBindingCurrent
                let admissionDecision = await runtimeHost.w25_decideLifecycleAdmission(
                    authority: sessionLifecycleAuthority,
                    persistence: persistence,
                    targetWorkspaceID: expectedWorkspaceID,
                    bindingStillCurrent: bindingStillCurrent
                )
                switch admissionDecision {
                case .commit:
                    shouldRollback = false
                    return installedBinding.sessionID
                case let .rollback(reason):
                    await runtimeHost.w25_recordLifecycleEvent(
                        authority: sessionLifecycleAuthority,
                        event: .init(
                            caller: .agentRunStart,
                            intent: .createOrContinue,
                            phase: .beforeProviderStart,
                            decision: .rejected,
                            identity: nil,
                            previousSessionID: nil,
                            currentSessionID: installedBinding.sessionID,
                            isPinned: workspaceManager.composeTab(with: tabID)?.isPinned ?? false,
                            isLive: true,
                            isActive: workspaceManager.activeWorkspace?.activeComposeTabID == tabID,
                            isProtected: false,
                            workspaceSaveResult: persistence.diagnosticCategory,
                            reason: reason.rawValue
                        )
                    )
                    throw MCPError.internalError(
                        "The Agent session binding was rejected by workspace persistence. No provider was started."
                    )
                }
            } catch {
                if shouldRollback {
                    await rollbackProvisionalSessionBinding(
                        installedBinding,
                        transitionGeneration: installedTransitionGeneration,
                        restoreForegroundDraft: original.isForegroundAgentDraft,
                        tabID: tabID,
                        session: session,
                        workspaceID: expectedWorkspaceID,
                        workspaceManager: workspaceManager
                    )
                }
                throw error
            }
        }
    }

    private func rollbackProvisionalSessionBinding(
        _ installedBinding: AgentPersistentSessionBindingIdentity,
        transitionGeneration: UInt64,
        restoreForegroundDraft: Bool,
        tabID: UUID,
        session: TabSession,
        workspaceID: UUID,
        workspaceManager: WorkspaceManagerViewModel
    ) async {
        guard await runtimeHost.w25_sessionMatchesBindingAndGeneration(
            tabID: tabID,
            expectedSessionObjectID: ObjectIdentifier(session),
            installedBinding: installedBinding,
            transitionGeneration: transitionGeneration
        ),
            workspaceManager.composeTabCarrierWorkspace(workspaceID: workspaceID) != nil,
            let owner = workspaceManager.uniqueSessionCarrier(tabID: tabID, workspaceID: workspaceID),
            owner.tab.activeAgentSessionID == installedBinding.sessionID,
            workspaceManager.compareAndSetActiveAgentSessionID(
                expected: installedBinding.sessionID,
                replacement: nil,
                forTabID: tabID,
                inWorkspaceID: workspaceID,
                restoreForegroundDraft: restoreForegroundDraft
            )
        else { return }

        _ = await installPersistentSessionBinding(
            sessionID: nil,
            on: session,
            mutationTarget: .runtimeOnly,
            invalidateAsyncWork: true
        )
    }

    /// Closes the provisional recovery claim once a target becomes externally real.
    func mcpAcceptSessionTarget(_ target: MCPSessionTarget) {
        let host = runtimeHost
        let claim = target.recoveryClaim
        _ = claim?.markAcceptedSync()
        if let recoveryID = claim?.identity.recoveryID {
            host.w25SnapshotCache.withLock { cache in
                cache.provisionalClaimStateByRecoveryID[recoveryID] = claim?.liveState
                if let sessionID = target.sessionID {
                    let hasOtherUnsettled = cache.provisionalTargetsByRecoveryID.values.contains { entry in
                        entry.sessionID == sessionID
                            && entry.recoveryClaim?.identity.recoveryID != recoveryID
                            && entry.recoveryClaim?.liveState != .accepted
                            && entry.recoveryClaim?.liveState != .complete
                    }
                    if !hasOtherUnsettled {
                        cache.unsettledProvisionalSessionIDs.remove(sessionID)
                    }
                }
            }
        }
        Task {
            await host.w25_markProvisionalClaimAccepted(claim)
        }
        releaseOutstandingProvisionalMCPSessionTarget(target)
    }

    /// Discard a session target created by `mcpResolveOrCreateSessionTarget` when a later step
    /// fails before its acceptance boundary. Claimed targets recover the exact workspace captured
    /// by durable admission; accepted targets retain their durable ownership.
    @discardableResult
    func mcpDiscardSessionTarget(_ target: MCPSessionTarget) async -> MCPSessionTargetDiscardResult {
        guard let claim = target.recoveryClaim else {
            switch target.origin {
            case .existingSession, .existingTab:
                return .complete
            case .createdNewTab, .createdForSessionResume:
                break
            }
            await mcpDiscardClaimlessSessionTarget(target)
            return .complete
        }
        let initialState = await runtimeHost.w25_provisionalClaimState(claim)
        switch initialState {
        case .accepted, .complete:
            releaseOutstandingProvisionalMCPSessionTarget(target)
            return .complete
        case .provisional, .recoveringWorkspace, .workspaceRecovered, .blockedManual:
            break
        }
        guard mcpSessionTargetDiscardAuthorityIsCurrent(target) else {
            if case .blockedManual = initialState {
                return .retainedForRetry
            }
            await runtimeHost.w25_markProvisionalClaimComplete(claim)
            workspaceManager?.finishProvisionalAgentAdmissionRecovery(claim.identity)
            releaseOutstandingProvisionalMCPSessionTarget(target)
            return .complete
        }
        let recoveryID = claim.identity.recoveryID
        if pendingMCPSessionTargetDiscards[recoveryID] == nil {
            pendingMCPSessionTargetDiscards[recoveryID] = PendingMCPSessionTargetDiscard(
                target: target,
                provisionalIndexEntry: target.sessionID.flatMap { ownerValidatedSessionIndex[$0] }
            )
        }
        guard let task = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID) else {
            return await runtimeHost.w25_provisionalClaimState(claim) == .complete ? .complete : .retainedForRetry
        }
        return await task.value
    }

    private func triggerPendingMCPSessionTargetDiscardRetries() {
        for recoveryID in pendingMCPSessionTargetDiscards.keys where
            pendingMCPSessionTargetDiscards[recoveryID]?.attempt == nil
        {
            _ = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID)
        }
    }

    private func launchPendingMCPSessionTargetDiscardAttempt(
        recoveryID: UUID
    ) -> Task<MCPSessionTargetDiscardResult, Never>? {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID] else { return nil }
        if let attempt = pending.attempt {
            return attempt.task
        }
        let attemptID = UUID()
        let task = Task<MCPSessionTargetDiscardResult, Never> { @MainActor [weak self] in
            guard let self else { return .retainedForRetry }
            let result = await performPendingMCPSessionTargetDiscard(recoveryID: recoveryID)
            finishPendingMCPSessionTargetDiscardAttempt(
                recoveryID: recoveryID,
                attemptID: attemptID,
                result: result
            )
            return result
        }
        pending.attempt = (attemptID, task)
        pendingMCPSessionTargetDiscards[recoveryID] = pending
        return task
    }

    private func finishPendingMCPSessionTargetDiscardAttempt(
        recoveryID: UUID,
        attemptID: UUID,
        result: MCPSessionTargetDiscardResult
    ) {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID],
              pending.attempt?.id == attemptID
        else { return }
        pending.attempt = nil
        if result == .complete {
            pendingMCPSessionTargetDiscards.removeValue(forKey: recoveryID)
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID.removeValue(forKey: recoveryID)
            releaseOutstandingProvisionalMCPSessionTarget(pending.target)
            return
        }
        let shouldStartAutomaticRetry = !pending.automaticRetryStarted
        pending.automaticRetryStarted = true
        pendingMCPSessionTargetDiscards[recoveryID] = pending
        if shouldStartAutomaticRetry {
            _ = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID)
        }
    }

    private func performPendingMCPSessionTargetDiscard(
        recoveryID: UUID
    ) async -> MCPSessionTargetDiscardResult {
        guard let pending = pendingMCPSessionTargetDiscards[recoveryID],
              let claim = pending.target.recoveryClaim,
              let workspaceManager
        else { return .complete }
        let target = pending.target
        let identity = claim.identity
        guard await pendingMCPSessionTargetDiscardIsCurrent(
            recoveryID: recoveryID,
            target: target,
            claim: claim
        ) else {
            await runtimeHost.w25_markProvisionalClaimComplete(claim)
            return .complete
        }
        do {
            return try await workspaceManager.withAgentSessionAdmission(
                workspaceID: identity.workspaceID,
                admissionID: identity.recoveryID,
                kind: .discard,
                classifyOutcome: { (result: MCPSessionTargetDiscardResult) in
                    result == .complete ? .committed : .rejected
                }
            ) {
                switch await runtimeHost.w25_provisionalClaimState(claim) {
                case .accepted, .complete:
                    return .complete
                case .provisional:
                    guard await provisionalTargetStillOwnsCanonicalRecovery(target, claim: claim) else {
                        await runtimeHost.w25_markProvisionalClaimComplete(claim)
                        return .complete
                    }
                    await capturePendingMCPSessionTargetDiscardArtifacts(recoveryID: recoveryID)
                    guard pendingMCPSessionTargetDiscards[recoveryID] != nil,
                          await provisionalTargetStillOwnsCanonicalRecovery(target, claim: claim)
                    else {
                        await runtimeHost.w25_markProvisionalClaimComplete(claim)
                        return .complete
                    }
                    guard await runtimeHost.w25_beginProvisionalWorkspaceRecovery(claim) else {
                        return .retainedForRetry
                    }
                    await detachProvisionalMCPSessionTarget(target)
                    guard await pendingMCPSessionTargetDiscardIsCurrent(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    ) else { return .complete }
                case .recoveringWorkspace:
                    break
                case .workspaceRecovered:
                    await detachProvisionalMCPSessionTarget(target)
                    guard await pendingMCPSessionTargetDiscardIsCurrent(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    ) else { return .complete }
                    return await finishProvisionalMCPSessionTargetArtifacts(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    )
                case .blockedManual:
                    guard await runtimeHost.w25_resumeBlockedProvisionalWorkspaceRecovery(claim) else {
                        return .retainedForRetry
                    }
                }

                let recoveryMutation = await runtimeHost.w25_provisionalClaimRecoveryMutation(claim)
                let outcome = await workspaceManager.recoverProvisionalAgentAdmission(
                    identity, mutation: recoveryMutation
                )
                guard await pendingMCPSessionTargetDiscardIsCurrent(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                ) else { return .complete }
                switch outcome {
                case .recovered, .alreadyRecovered, .localOnly:
                    guard await runtimeHost.w25_markProvisionalWorkspaceRecovered(claim) else {
                        return await runtimeHost.w25_provisionalClaimState(claim) == .complete
                            ? .complete : .retainedForRetry
                    }
                case .ownershipChanged:
                    await runtimeHost.w25_markProvisionalClaimComplete(claim)
                    return .complete
                case let .blockedManual(category):
                    await runtimeHost.w25_markProvisionalBlockedForManualRecovery(claim, category: category)
                    return .retainedForRetry
                case .retryablePartial, .failed:
                    return .retainedForRetry
                }
                await detachProvisionalMCPSessionTarget(target)
                guard await pendingMCPSessionTargetDiscardIsCurrent(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                ) else { return .complete }
                return await finishProvisionalMCPSessionTargetArtifacts(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                )
            }
        } catch {
            return .retainedForRetry
        }
    }

    private func establishMCPSessionTargetDiscardAuthority(
        _ discardAuthorityID: UUID,
        sessionID: UUID,
        workspaceID: UUID
    ) async throws {
        #if DEBUG
            await test_beforeMCPSessionTargetDiscardAuthorityEstablishment?(sessionID)
        #endif
        if let worker = workspaceManager?.workspaceAgentAdmissionCoordinator.cancelledStartWorker(
            workspaceID: workspaceID, sessionID: sessionID
        ) {
            await worker.value
            try Task.checkCancellation()
        }
        let supersededRecoveryIDs = pendingMCPSessionTargetDiscards.compactMap { recoveryID, pending -> UUID? in
            guard pending.target.sessionID == sessionID,
                  pending.target.discardAuthorityID != discardAuthorityID
            else { return nil }
            return recoveryID
        }
        // Retirement keeps the older attempt's mutation authority while the successor waits.
        // Both paths acquire this boundary before the workspace lease, so neither can deadlock
        // by holding one lease while waiting for the other.
        for recoveryID in supersededRecoveryIDs {
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID[recoveryID] = sessionID
        }

        for recoveryID in supersededRecoveryIDs {
            if pendingMCPSessionTargetDiscards[recoveryID]?.attempt == nil {
                _ = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID)
            }
            while let attempt = pendingMCPSessionTargetDiscards[recoveryID]?.attempt?.task {
                _ = await attempt.value
                try Task.checkCancellation()
            }
        }
        let unsettledRecoveryIDs = supersededRecoveryIDs.filter {
            pendingMCPSessionTargetDiscards[$0] != nil
        }
        for recoveryID in supersededRecoveryIDs where !unsettledRecoveryIDs.contains(recoveryID) {
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID.removeValue(forKey: recoveryID)
        }
        guard unsettledRecoveryIDs.isEmpty else {
            throw MCPError.internalError(
                "The previous Agent session target is still retiring. Retry after cleanup settles."
            )
        }
        let hasOtherOutstandingTargets = await runtimeHost.w25_hasOtherOutstandingProvisionalTargets(
            sessionID: sessionID,
            excludingDiscardAuthorityID: discardAuthorityID
        )
        guard !hasOtherOutstandingTargets,
              mcpSessionTargetDiscardAuthorityBySessionID[sessionID] == nil
        else {
            throw MCPError.internalError(
                "The previous Agent session target is still provisional. Retry after it settles."
            )
        }
        guard workspaceManager?.reserveProvisionalAgentSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: discardAuthorityID
        ) == true else {
            throw MCPError.internalError(
                "The Agent session target is still provisional in another window. Retry after it settles."
            )
        }
        mcpSessionTargetDiscardAuthorityBySessionID[sessionID] = MCPSessionTargetDiscardAuthority(
            authorityID: discardAuthorityID,
            workspaceID: workspaceID
        )
        #if DEBUG
            await test_afterMCPSessionTargetDiscardRetired?(sessionID)
        #endif
        do {
            try Task.checkCancellation()
        } catch {
            releaseMCPSessionTargetDiscardAuthority(discardAuthorityID, sessionID: sessionID)
            throw error
        }
    }

    func registerOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
        guard let recoveryID = target.recoveryClaim?.identity.recoveryID else { return }
        let host = runtimeHost
        host.w25SnapshotCache.withLock { $0.provisionalTargetsByRecoveryID[recoveryID] = target }
        Task {
            await host.w25_registerOutstandingProvisionalTarget(target, recoveryID: recoveryID)
        }
        if let lifecycleIdentity = target.lifecycleIdentity,
           let sessionID = target.sessionID,
           let session = sessions[target.tabID],
           agentSessionLifecycleIdentity(
               tabID: target.tabID,
               expectedSessionID: sessionID
           ) == lifecycleIdentity
        {
            provisionalRuntimeTargetIdentityByRecoveryID[recoveryID] = .init(
                sessionObjectIdentifier: ObjectIdentifier(session),
                lifecycleIdentity: lifecycleIdentity
            )
        }
    }

    func outstandingProvisionalMCPSessionTargetMatches(_ target: MCPSessionTarget) -> Bool {
        runtimeHost.w25_outstandingProvisionalTargetMatchesSnapshot(target)
    }

    func requireSettledClaimlessMCPSessionTarget(
        _ target: MCPSessionTarget,
        discardAuthorityID: UUID?
    ) throws {
        guard let sessionID = target.sessionID else { return }
        if let discardAuthorityID {
            guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID else {
                throw MCPError.invalidParams("The Agent session target authority changed during resolution.")
            }
        } else {
            guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID] == nil else {
                throw MCPError.invalidParams("The Agent session target is still provisional.")
            }
        }
        guard !runtimeHost.w25_hasUnsettledProvisionalTargetSnapshot(sessionID: sessionID),
              !pendingMCPSessionTargetDiscards.values.contains(where: { $0.target.sessionID == sessionID }),
              !retiringMCPSessionTargetDiscardSessionIDByRecoveryID.values.contains(sessionID)
        else {
            throw MCPError.invalidParams("The Agent session target is still provisional.")
        }
    }

    /// Stop is a control read, so it must not mutate a session whose recovery owner has not settled.
    func mcpSettledLiveSessionForStop(sessionID: UUID) async throws -> TabSession? {
        try await runtimeHost.w25_mcpSettledLiveSessionForStop(sessionID: sessionID)
    }

    private func releaseOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
        guard let recoveryID = target.recoveryClaim?.identity.recoveryID else { return }
        if outstandingProvisionalMCPSessionTargetMatches(target) {
            let host = runtimeHost
            host.w25SnapshotCache.withLock { _ = $0.provisionalTargetsByRecoveryID.removeValue(forKey: recoveryID) }
            Task {
                await host.w25_removeOutstandingProvisionalTarget(recoveryID: recoveryID)
            }
            provisionalRuntimeTargetIdentityByRecoveryID.removeValue(forKey: recoveryID)
        }
        guard let sessionID = target.sessionID,
              let discardAuthorityID = target.discardAuthorityID
        else { return }
        releaseMCPSessionTargetDiscardAuthority(discardAuthorityID, sessionID: sessionID)
    }

    private func releaseMCPSessionTargetDiscardAuthority(
        _ discardAuthorityID: UUID,
        sessionID: UUID
    ) {
        guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID,
              let authority = mcpSessionTargetDiscardAuthorityBySessionID.removeValue(forKey: sessionID)
        else { return }
        if let workspaceID = authority.workspaceID {
            workspaceManager?.releaseProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: discardAuthorityID
            )
        }
    }

    func mcpSessionTargetDiscardAuthorityIsCurrent(_ target: MCPSessionTarget) -> Bool {
        guard let sessionID = target.sessionID,
              let discardAuthorityID = target.discardAuthorityID
        else { return false }
        return mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID
    }

    private func pendingMCPSessionTargetDiscardIsCurrent(
        recoveryID: UUID,
        target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) async -> Bool {
        let ownsMutationBoundary = mcpSessionTargetDiscardAuthorityIsCurrent(target)
            || retiringMCPSessionTargetDiscardSessionIDByRecoveryID[recoveryID] == target.sessionID
        let state = await runtimeHost.w25_provisionalClaimState(claim)
        return pendingMCPSessionTargetDiscards[recoveryID]?.target.discardAuthorityID == target.discardAuthorityID
            && ownsMutationBoundary
            && state != .complete
            && state != .accepted
    }

    private func capturePendingMCPSessionTargetDiscardArtifacts(recoveryID: UUID) async {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID],
              let sessionID = pending.target.sessionID
        else { return }
        if let store = workspaceFileContextStore {
            pending.worktreeOwnershipToken = await store.currentSessionWorktreeOwnershipToken(ownerID: sessionID)
        }
        pendingMCPSessionTargetDiscards[recoveryID] = pending
    }

    private func provisionalTargetStillOwnsCanonicalRecovery(
        _ target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) async -> Bool {
        let identity = claim.identity
        let state = await runtimeHost.w25_provisionalClaimState(claim)
        guard state == .provisional,
              identity.tabID == target.tabID,
              identity.sessionID == target.sessionID,
              mcpSessionTargetDiscardAuthorityIsCurrent(target)
        else { return false }
        return await runtimeHost.w25_outstandingProvisionalTargetMatchesAsync(target)
    }

    private func detachProvisionalMCPSessionTarget(_ target: MCPSessionTarget) async {
        guard let claim = target.recoveryClaim,
              let sessionID = target.sessionID,
              let runtimeIdentity = provisionalRuntimeTargetIdentityByRecoveryID[
                  claim.identity.recoveryID
              ],
              runtimeIdentity.lifecycleIdentity == target.lifecycleIdentity,
              let session = sessions[target.tabID],
              ObjectIdentifier(session) == runtimeIdentity.sessionObjectIdentifier,
              agentSessionLifecycleIdentity(
                  tabID: target.tabID,
                  expectedSessionID: sessionID
              ) == runtimeIdentity.lifecycleIdentity
        else { return }
        let originatingHost = runtimeHost
        let sessionObjectID = ObjectIdentifier(session)
        func stillOwnsMainActorIdentity() -> Bool {
            guard runtimeHost === originatingHost,
                  let live = sessions[target.tabID],
                  ObjectIdentifier(live) == sessionObjectID,
                  agentSessionLifecycleIdentity(
                      tabID: target.tabID,
                      expectedSessionID: sessionID
                  ) == runtimeIdentity.lifecycleIdentity
            else { return false }
            return true
        }
        let detached = await originatingHost.w25_detachProvisionalMCPSessionTarget(
            tabID: target.tabID,
            sessionID: sessionID,
            expectedSessionObjectID: sessionObjectID,
            approvalStore: applyEditsApprovalStore,
            ensureRunService: { [weak self] in
                _ = await self?.w25_ensureRunService()
            },
            stillOwnsMainActorIdentity: { [weak self] in
                self?.runtimeHost === originatingHost
                    && self?.sessions[target.tabID].map(ObjectIdentifier.init) == sessionObjectID
                    && self?.agentSessionLifecycleIdentity(
                        tabID: target.tabID,
                        expectedSessionID: sessionID
                    ) == runtimeIdentity.lifecycleIdentity
            },
            cancelPersistedLoadOnMain: { [weak self] in
                if let live = self?.sessions[target.tabID],
                   ObjectIdentifier(live) == sessionObjectID
                {
                    self?.cancelPersistedLoad(for: live)
                }
            }
        )
        guard detached else { return }
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: session,
            reason: "provisional_admission_recovery"
        )
        guard stillOwnsMainActorIdentity() else { return }
        removeRuntimeSession(tabID: target.tabID)
        guard runtimeHost === originatingHost, sessions[target.tabID] == nil else { return }
        if pendingTabIDForLoad == target.tabID {
            pendingTabIDForLoad = nil
        }
        if activeSessionLoadInProgressTabID == target.tabID {
            activeSessionLoadInProgressTabID = nil
        }
        removePendingUIRefresh(for: target.tabID)
        tabsWithActiveAgentRun.remove(target.tabID)
        mcpControlledTabIDs.remove(target.tabID)
        if provisionalParentSessionIDBySessionID[sessionID] != nil {
            provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func finishProvisionalMCPSessionTargetArtifacts(
        recoveryID: UUID,
        target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) async -> MCPSessionTargetDiscardResult {
        let initialState = await runtimeHost.w25_provisionalClaimState(claim)
        guard initialState == .workspaceRecovered,
              let sessionID = target.sessionID,
              let workspaceManager,
              let workspace = workspaceManager.workspace(withID: claim.identity.workspaceID),
              let pending = pendingMCPSessionTargetDiscards[recoveryID]
        else { return initialState == .complete ? .complete : .retainedForRetry }

        guard await !provisionalArtifactsHaveSuccessor(pending, sessionID: sessionID) else {
            await runtimeHost.w25_markProvisionalClaimComplete(claim)
            return .complete
        }

        @MainActor func recoveryStillOwnsArtifacts() async -> Bool {
            guard await pendingMCPSessionTargetDiscardIsCurrent(
                recoveryID: recoveryID,
                target: target,
                claim: claim
            ), let current = pendingMCPSessionTargetDiscards[recoveryID],
            await !provisionalArtifactsHaveSuccessor(current, sessionID: sessionID)
            else {
                await runtimeHost.w25_markProvisionalClaimComplete(claim)
                return false
            }
            return true
        }

        let recoveryMutation = await runtimeHost.w25_provisionalClaimRecoveryMutation(claim)
        if recoveryMutation.isClearBinding {
            do {
                try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
                    try await agentSessionDeleter(sessionID, workspace)
                }
            } catch {
                return .retainedForRetry
            }
            guard await recoveryStillOwnsArtifacts() else { return .complete }
        } else if target.origin == .createdNewTab {
            let failures = await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
                await agentSessionsBatchDeleter([target.tabID], workspace)
            }
            guard failures[target.tabID] == nil else { return .retainedForRetry }
            guard await recoveryStillOwnsArtifacts() else { return .complete }
        }

        if let token = pending.worktreeOwnershipToken,
           let store = workspaceFileContextStore
        {
            _ = await store.releaseSessionWorktreeOwnership(ifOwnedBy: token)
            guard await recoveryStillOwnsArtifacts() else { return .complete }
        }

        if sessionIndexStore.sessionIndexOwner?.workspaceID == claim.identity.workspaceID,
           let provisionalIndexEntry = pending.provisionalIndexEntry,
           ownerValidatedSessionIndex[sessionID] == provisionalIndexEntry
        {
            if target.origin == .createdForSessionResume,
               let restoreEntry = target.discardRestoreIndexEntry
            {
                applyLocalSessionIndexUpsert(restoreEntry)
            } else {
                removeSessionIndex(sessionID: sessionID)
            }
        }
        await runtimeHost.w25_markProvisionalClaimComplete(claim)
        if let discardAuthorityID = target.discardAuthorityID {
            releaseMCPSessionTargetDiscardAuthority(
                discardAuthorityID,
                sessionID: sessionID
            )
        }
        return .complete
    }

    private func provisionalArtifactsHaveSuccessor(
        _ pending: PendingMCPSessionTargetDiscard,
        sessionID: UUID
    ) async -> Bool {
        if await runtimeHost.w25_hasAnyLiveSession(sessionID: sessionID) {
            return true
        }
        let workspaces = workspaceManager?.workspaces
            ?? lastKnownWorkspaceSnapshot.map { [$0] }
            ?? []
        if workspaces.contains(where: { workspace in
            workspace.composeTabs.contains(where: { $0.activeAgentSessionID == sessionID })
                || workspace.stashedTabs.contains(where: { $0.tab.activeAgentSessionID == sessionID })
        }) {
            return true
        }
        if let currentIndexEntry = ownerValidatedSessionIndex[sessionID] {
            return currentIndexEntry != pending.provisionalIndexEntry
        }
        return false
    }

    private func mcpDiscardClaimlessSessionTarget(_ target: MCPSessionTarget) async {
        if let sessionID = target.sessionID {
            await releaseSessionWorktreeOwnership(sessionID: sessionID)
            await runtimeHost.w25_removeOracleReviewContexts(sessionID: sessionID)
            await mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            if let entry = ownerValidatedSessionIndex[sessionID], entry.tabID == target.tabID {
                if target.origin == .createdForSessionResume,
                   let restoreEntry = target.discardRestoreIndexEntry
                {
                    applyLocalSessionIndexUpsert(restoreEntry)
                } else {
                    removeSessionIndex(sessionID: sessionID)
                }
            }
        }
        removeRuntimeSession(tabID: target.tabID)
        tabsWithActiveAgentRun.remove(target.tabID)
        mcpControlledTabIDs.remove(target.tabID)
        await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
            await promptManager?.closeComposeTab(target.tabID)
        }
    }
}
