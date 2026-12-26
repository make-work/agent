import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Execution-location transactions belong to the exact writer, not its presenting tab. The host
/// supplies resource/protocol adapters; this owner sequences preparation, effects and persistence.
@AgentSessionActor
final class AgentSessionWorktreeRuntime {
    enum Confirmation: Equatable {
        case startedThreadRestart
        case activeRunStop
    }

    enum Intent {
        case initialSend
        case userExecutionLocationChange(confirmation: Confirmation?)
        case externalManagement
    }

    enum TransitionError: LocalizedError {
        case unavailable(String)
        case stale
        case confirmationRequired(Confirmation)
        case retainedWorktree(path: String, underlying: String)

        var errorDescription: String? {
            switch self {
            case let .unavailable(message): message
            case .stale: "The thread changed while its execution location was being prepared. Try again."
            case .confirmationRequired(.startedThreadRestart): "Changing execution location restarts the agent context and requires confirmation."
            case .confirmationRequired(.activeRunStop): "Changing execution location stops the active run and requires confirmation."
            case let .retainedWorktree(path, underlying):
                "The new worktree was created at \(path), but the thread could not be switched. It was not removed. Error: \(underlying)"
            }
        }
    }

    /// An effect already happened. This is never a retryable pre-effect refusal, even if authority
    /// was revoked, cancellation arrived, or the originating writer disappeared before its save.
    struct PartialTransition: LocalizedError {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let bindingsPublished: Bool
        let providerRetired: Bool
        let recoverySaved: Bool
        let detail: String
        var cause: Error?

        var errorDescription: String? {
            "Execution-location change for session \(writer.sessionID): bindings published=\(bindingsPublished), provider retired=\(providerRetired), recovery saved=\(recoverySaved). \(detail) Inspect the session before retrying; no turn was replayed."
        }
    }

    struct Resources {
        private let store: WorkspaceFileContextStore?
        let fallbackWorkspacePath: String?
        let declaredRepoPaths: [String]
        let storageDirectory: URL?
        private let retainedRoots: AgentHostWorkspaceResources.Lease?
        /// Hydrating a saved session does not imply its workspace roots have finished loading.
        let awaitRootReadiness: @AgentSessionActor () async throws -> Void
        let validatePlacement: (@AgentSessionActor () async throws -> Void)?
        let isCurrent: @AgentSessionActor () -> Bool

        init(
            store: WorkspaceFileContextStore?, fallbackWorkspacePath: String?,
            declaredRepoPaths: [String], storageDirectory: URL? = nil,
            retainedRoots: AgentHostWorkspaceResources.Lease? = nil,
            awaitRootReadiness: @escaping @AgentSessionActor () async throws -> Void,
            validatePlacement: (@AgentSessionActor () async throws -> Void)? = nil,
            isCurrent: @escaping @AgentSessionActor () -> Bool
        ) {
            self.store = store
            self.fallbackWorkspacePath = fallbackWorkspacePath
            self.declaredRepoPaths = declaredRepoPaths
            self.storageDirectory = storageDirectory
            self.retainedRoots = retainedRoots
            self.awaitRootReadiness = awaitRootReadiness
            self.validatePlacement = validatePlacement
            self.isCurrent = isCurrent
        }

        @AgentSessionActor
        func logicalRoots() async throws -> [WorkspaceRootRef] {
            try await awaitRootReadiness()
            if let retainedRoots { return retainedRoots.roots }
            guard let store else { throw TransitionError.stale }
            return await store.rootRefs(scope: .visibleWorkspace)
        }

        @AgentSessionActor
        func lookup(
            for source: AgentWorkspaceLookupContextSource
        ) async throws -> (context: WorkspaceLookupContext, roots: [WorkspaceRootRef], mappings: [DomainMutationPhysicalRootMapping]) {
            try await awaitRootReadiness()
            guard let store else { throw TransitionError.stale }
            let lookup: WorkspaceLookupContext = if let retainedRoots {
                try await retainedRoots.lookupContext(for: source)
            } else {
                try await AgentWorkspaceLookupContextResolver.requiredLookupContext(source: source, store: store)
            }
            let roots = await store.rootRefs(scope: lookup.rootScope)
            let mappings = await lookup.domainMutationPhysicalRootMappings(store: store)
            guard isCurrent() else { throw TransitionError.stale }
            return (lookup, roots, mappings)
        }

        @AgentSessionActor
        func makeBindingMaterializer() -> WorkspaceRootBindingProjectionMaterializer? {
            store.map(WorkspaceRootBindingProjectionMaterializer.init(store:))
        }

        func refreshMergedWorktree(at path: String) async {
            _ = await store?.awaitAppliedIngressForExplicitRequest(userPath: path, fallbackScope: .allLoaded)
        }

        #if DEBUG
            var test_store: WorkspaceFileContextStore? {
                store
            }
        #endif
    }

    /// Call-scoped provenance captured before repository discovery, authorization or creation awaits.
    /// Never store this on a session: the command retains its originating session.
    @AgentSessionActor
    struct Admission {
        let command: AgentSessionRuntimeStore.Command
        let resources: Resources
        let bindings: [AgentSessionWorktreeBinding]

        var session: AgentTabSession {
            command.writer.session
        }

        var isCurrent: Bool {
            command.isCurrent && resources.isCurrent() && session.worktreeBindings == bindings
        }

        func requireCurrent() throws {
            try Task.checkCancellation()
            guard isCurrent else { throw TransitionError.stale }
        }
    }

    func admit(_ command: AgentSessionRuntimeStore.Command) throws -> Admission {
        guard let scope, command.writer.scope === scope, command.isCurrent else { throw TransitionError.stale }
        try Task.checkCancellation()
        guard let resources = captureResources?(command), resources.isCurrent() else {
            throw TransitionError.unavailable("The session's execution workspace is unavailable.")
        }
        return Admission(command: command, resources: resources, bindings: command.writer.session.worktreeBindings)
    }

    /// Canonical hosts borrow their own activation at ingress. Legacy callers keep the
    /// synchronous presenter adapter until visible composition is switched over.
    func admitForExecution(_ command: AgentSessionRuntimeStore.Command) async throws -> Admission {
        guard let scope, command.writer.scope === scope, command.isCurrent else { throw TransitionError.stale }
        guard let host = scope.executableHost, let activation = host.workspaceActivation else {
            return try admit(command)
        }
        let bindings = command.writer.session.worktreeBindings
        #if DEBUG
            await test_beforeCanonicalAdmissionCapture?()
        #endif
        let admission = try await activation.captureWorktreeAdmission(command: command, route: host.route)
        #if DEBUG
            await test_afterCanonicalAdmissionCapture?()
        #endif
        try admission.requireCurrent()
        guard admission.bindings == bindings else { throw TransitionError.stale }
        return admission
    }

    struct Effects {
        let drainOracle: @AgentSessionActor (AgentTabSession) async -> Bool
        let cancelRun: @AgentSessionActor (AgentTabSession) async -> Void
        let stageRecovery: @AgentSessionActor (AgentSessionRuntimeStore.Command) async -> AgentSessionHandoffRuntime.RecoveryResult
        /// Must detach synchronously before its first await and retire only captured instances.
        let retireProvider: @AgentSessionActor (AgentTabSession) async -> Void
    }

    struct WorktreeBindingsChange: Equatable, Sendable {
        let tabID: UUID
        let sessionID: UUID?
        let bindingSummaries: [AgentSessionWorktreeBindingSummary]
    }

    struct OversightLocationSnapshot: Equatable, Sendable {
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let persistentBindingGeneration: UUID?
        let bindingTransitionGeneration: UInt64
        let label: String

        init(_ projection: AgentSessionLinkLocationProjection) {
            windowID = projection.endpoint.windowID
            workspaceID = projection.endpoint.workspaceID
            tabID = projection.endpoint.tabID
            sessionID = projection.endpoint.sessionID
            persistentBindingGeneration = projection.endpoint.persistentBindingGeneration
            bindingTransitionGeneration = projection.endpoint.bindingTransitionGeneration
            label = projection.label
        }

        var projection: AgentSessionLinkLocationProjection {
            AgentSessionLinkLocationProjection(
                endpoint: DomainAgentSessionLinkEndpointIdentity(
                    windowID: windowID,
                    workspaceID: workspaceID,
                    tabID: tabID,
                    sessionID: sessionID,
                    persistentBindingGeneration: persistentBindingGeneration,
                    bindingTransitionGeneration: bindingTransitionGeneration
                ),
                label: label
            )
        }
    }

    struct CommitBindingsResult: Equatable, Sendable {
        let previousBindings: [AgentSessionWorktreeBinding]
        let change: WorktreeBindingsChange
    }

    struct InAppGitBranchSwitchOutcome: Equatable, Sendable {
        let didUpdateBinding: Bool
        let didAppendNote: Bool
        let change: WorktreeBindingsChange
    }

    struct Presentation {
        let gateChanged: @Sendable (UUID) async -> Void
        let location: @Sendable (UUID) async -> OversightLocationSnapshot?
        let bindingsChanged: @Sendable (WorktreeBindingsChange, OversightLocationSnapshot?) async -> Void
        let recoveryChanged: @Sendable () async -> Void
    }

    private(set) weak var scope: AgentSessionRuntimeStore.Scope?
    /// Host-composed launcher; the runtime worker never depends on a presenting VM.
    var terminalContinuationLauncher: (@AgentSessionActor (AgentSessionRuntimeStore.Command, String, AgentDirectRunStartOptions, AgentRunStartOutcomeRecorder) async -> Void)?
    var captureResources: (@AgentSessionActor (AgentSessionRuntimeStore.Command) -> Resources?)?
    var effects: Effects?
    var presentation: Presentation?
    private(set) var pendingTransitions = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    var mergeOwners: [UUID: UUID] = [:]
    #if DEBUG
        var test_beforeCanonicalAdmissionCapture: (@AgentSessionActor () async -> Void)?
        var test_afterCanonicalAdmissionCapture: (@AgentSessionActor () async -> Void)?
    #endif

    func beginPendingOperation() {
        pendingTransitions += 1
    }

    func endPendingOperation() {
        pendingTransitions -= 1
        scope?.noteSettlementChanged()
        if pendingTransitions == 0 {
            let waiters = drainWaiters
            drainWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    func waitForTransitions() async {
        guard pendingTransitions > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    @discardableResult
    func transition(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        command: AgentSessionRuntimeStore.Command,
        intent: Intent,
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:],
        beforeCommit: (@AgentSessionActor () async throws -> Void)? = nil,
        revalidateAuthority: (@AgentSessionActor () async throws -> Void)? = nil,
        commitAuthority: (@AgentSessionActor (@AgentSessionActor () throws -> Void) throws -> Void)? = nil,
        afterCommit: (@AgentSessionActor () -> Void)? = nil
    ) async throws -> [AgentSessionWorktreeBinding] {
        guard let scope, command.writer.scope === scope, command.isCurrent else { throw TransitionError.stale }
        try Task.checkCancellation()
        // A synchronous command-level no-op does not need workspace resources. Callers that
        // suspended before entry use the admission overload, which validates their older snapshot.
        guard command.writer.session.worktreeBindings != desiredBindings else { return desiredBindings }
        return try await transition(
            desiredBindings, admission: admitForExecution(command), intent: intent,
            startupContext: startupContext, initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: beforeCommit, revalidateAuthority: revalidateAuthority,
            commitAuthority: commitAuthority, afterCommit: afterCommit
        )
    }

    @discardableResult
    func transition(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        admission: Admission,
        intent: Intent,
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:],
        beforeCommit: (@AgentSessionActor () async throws -> Void)? = nil,
        revalidateAuthority: (@AgentSessionActor () async throws -> Void)? = nil,
        commitAuthority: (@AgentSessionActor (@AgentSessionActor () throws -> Void) throws -> Void)? = nil,
        afterCommit: (@AgentSessionActor () -> Void)? = nil
    ) async throws -> [AgentSessionWorktreeBinding] {
        let command = admission.command
        guard let scope, command.writer.scope === scope else { throw TransitionError.stale }
        try admission.requireCurrent()
        let session = admission.session
        let sessionID = command.identity.sessionID
        let previousBindings = admission.bindings
        guard previousBindings != desiredBindings else { return previousBindings }
        let resources = admission.resources
        if let validatePlacement = resources.validatePlacement {
            try await validatePlacement()
            try await revalidateAuthority?()
            try admission.requireCurrent()
        }
        guard let effects else { throw TransitionError.unavailable("The session's execution workspace is unavailable.") }
        let requiresAcknowledgedSave = switch intent {
        case .externalManagement, .userExecutionLocationChange: true
        case .initialSend: false // The existing configured first-save owner acknowledges creation.
        }
        do { try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(desiredBindings) }
        catch { throw TransitionError.unavailable(error.localizedDescription) }
        guard mergeOwners[sessionID] == nil else {
            throw TransitionError.unavailable("A worktree merge or merge review is in progress for this session. Finish or cancel it before changing execution location.")
        }
        guard !session.worktreeBindingTransitionInProgress else { throw TransitionError.stale }
        beginPendingOperation()
        let gateOwner = UUID()
        session.worktreeBindingTransitionInProgress = true
        session.worktreeBindingTransitionOwner = gateOwner
        var ownsExecutionLocationGate = false
        func ownsOrigin() -> Bool {
            command.writer.ownsPersistentClaim && session.currentRestorationBindingToken == command.identity.restoration
        }
        var gateReleased = false
        func releaseGateSynchronously() -> Bool {
            guard !gateReleased else { return false }
            gateReleased = true
            endPendingOperation()
            // Release only this operation's resource leases, including after claim loss. A direct
            // successor setter clears the token, so old cleanup cannot release a successor gate.
            if session.worktreeBindingTransitionOwner == gateOwner {
                session.worktreeBindingTransitionInProgress = false
            }
            if session.executionLocationChangeOwner == gateOwner {
                session.isChangingExecutionLocation = false
            }
            return ownsOrigin()
        }
        func releaseGateAndNotify() async {
            if releaseGateSynchronously() {
                await presentation?.gateChanged(session.tabID)
            }
        }
        defer {
            if releaseGateSynchronously(), let gateChanged = presentation?.gateChanged {
                let tabID = session.tabID
                Task { await gateChanged(tabID) }
            }
        }
        func requireCurrent() throws {
            guard command.isCurrent, resources.isCurrent(), session.worktreeBindings == previousBindings,
                  session.composerState.dispatchingFiles.isEmpty, !scope.attachments.hasUnsettledFiles(for: session)
            else {
                throw TransitionError.stale
            }
        }
        func revalidate() async throws {
            try await revalidateAuthority?()
            try await resources.validatePlacement?()
            try requireCurrent()
        }
        if let startupContext { WorktreeStartupInstrumentation.record(.bindingTransitionStarted, context: startupContext) }
        let executionRootsChanged = Self.changesExecutionRoots(
            from: previousBindings, to: desiredBindings, fallbackWorkspacePath: resources.fallbackWorkspacePath
        )
        let changedDuringActiveRun = session.runState.isActive
        if changedDuringActiveRun, executionRootsChanged {
            switch intent {
            case .userExecutionLocationChange(confirmation: .activeRunStop): break
            case .userExecutionLocationChange: throw TransitionError.confirmationRequired(.activeRunStop)
            case .externalManagement:
                throw MCPError.invalidParams("Stop the active Agent run before changing its execution worktree. The in-flight prompt will not be migrated or replayed automatically.")
            case .initialSend: throw MCPError.invalidParams("A running Agent thread cannot apply an initial execution location.")
            }
        }
        if executionRootsChanged {
            guard await effects.drainOracle(session) else { throw TransitionError.stale }
            try requireCurrent()
        }
        if executionRootsChanged, case .externalManagement = intent {
            try Self.requireIdle(session)
            session.isChangingExecutionLocation = true
            session.executionLocationChangeOwner = gateOwner
            ownsExecutionLocationGate = true
            await presentation?.gateChanged(session.tabID)
            try await Self.requireIdleProvider(session)
            try requireCurrent()
            try Self.requireIdle(session, ownsExecutionLocationGate: true)
        }
        let materializer = resources.makeBindingMaterializer()
        let preparation: WorkspaceRootBindingProjectionPreparation?
        if let materializer {
            let visibleRoots: [WorkspaceRootRef]
            do {
                visibleRoots = try await resources.logicalRoots()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TransitionError {
                throw error
            } catch {
                throw TransitionError.unavailable(error.localizedDescription)
            }
            try requireCurrent()
            try Task.checkCancellation()
            do {
                preparation = try await materializer.prepare(
                    sessionID: sessionID, bindings: desiredBindings, visibleRoots: visibleRoots,
                    startupContext: startupContext, initializationHintsByBindingID: initializationHintsByBindingID
                )
            } catch { throw TransitionError.unavailable(error.localizedDescription) }
        } else if desiredBindings.isEmpty {
            preparation = nil
        } else {
            throw TransitionError.unavailable("The selected worktree roots could not be prepared for this thread.")
        }
        var ownershipCommitted = preparation == nil
        var providerContextInvalidated = false
        var bindingsPublished = false
        var handoffRollback: (previous: AgentPendingHandoffState, staged: AgentPendingHandoffState)?
        func saveOrigin() async -> Result<Void, AgentSessionPersistenceFailure> {
            // Cleanup may persist after command retirement, never after replacement/restoration.
            guard command.writer.isCurrent, resources.isCurrent() else {
                return .failure(.init(operation: .save, tabID: session.tabID, message: "The originating writer or workspace changed before persistence."))
            }
            return await Task<Result<Void, AgentSessionPersistenceFailure>, Never> {
                guard command.writer.isCurrent, resources.isCurrent() else {
                    return .failure(.init(operation: .save, tabID: session.tabID, message: "The originating writer changed before persistence."))
                }
                return await scope.persistence.flushSaveRequired(writer: command.writer)
            }.value
        }
        do {
            try requireCurrent()
            guard !executionRootsChanged || session.runState.isActive == changedDuringActiveRun else { throw TransitionError.stale }
            try Task.checkCancellation()
            if executionRootsChanged, case .externalManagement = intent {
                try Self.requireIdle(session, ownsExecutionLocationGate: ownsExecutionLocationGate)
                try await Self.requireIdleProvider(session)
                try requireCurrent()
                try Self.requireIdle(session, ownsExecutionLocationGate: ownsExecutionLocationGate)
            }
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(desiredBindings)
            try await revalidate()
            try await beforeCommit?()
            try requireCurrent()
            try await revalidate()
            try Task.checkCancellation()
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(desiredBindings)
            guard !executionRootsChanged || session.runState.isActive == changedDuringActiveRun else { throw TransitionError.stale }
            if executionRootsChanged, case .externalManagement = intent {
                try Self.requireIdle(session, ownsExecutionLocationGate: ownsExecutionLocationGate)
            }
            if executionRootsChanged {
                // An unstarted initial-location change has no provider history to recover.
                // Staging a handoff or marking provider retirement here would itself invalidate
                // initial-start eligibility on a pre-publish refusal (such as Stop).
                let needsRecovery = if !changedDuringActiveRun, case .initialSend = intent, session.hasEmptyIdleExecutionLocation {
                    false
                } else {
                    true
                }
                if changedDuringActiveRun {
                    // Terminal publication detaches the old runtime: a later failure is already
                    // partial even if this command never reaches the idle-retirement adapter.
                    providerContextInvalidated = true
                    await effects.cancelRun(session)
                    try requireCurrent()
                }
                guard !session.runState.isActive else { throw TransitionError.stale }
                if !changedDuringActiveRun {
                    try commitAuthority? {}
                    try requireCurrent()
                    if needsRecovery {
                        let previousHandoff = session.pendingHandoff
                        switch await effects.stageRecovery(command) {
                        case let .staged(staged): handoffRollback = (previousHandoff, staged)
                        case .unchanged: break
                        case .refused where session.pendingSelfWorktreeRelocation?.phase == .applying:
                            throw TransitionError.unavailable(
                                "The conversation could not be recovered for the new worktree. Automatic continuation stopped. The previous location is unchanged."
                            )
                        case .refused: throw TransitionError.stale
                        }
                    }
                    try requireCurrent()
                }
                if !changedDuringActiveRun || resources.validatePlacement != nil {
                    try await revalidate()
                }
                try commitAuthority? {}
                try requireCurrent()
                guard !session.runState.isActive else { throw TransitionError.stale }
                if needsRecovery {
                    providerContextInvalidated = true
                }
                await effects.retireProvider(session)
                try requireCurrent()
                guard !session.runState.isActive else { throw TransitionError.stale }
            }
            try await revalidate()
            try Task.checkCancellation()
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(desiredBindings)
            if let materializer, let preparation {
                // Placement validation can suspend. Recheck authority before installing ownership,
                // using the synchronous fence when the caller supplied one.
                if resources.validatePlacement != nil {
                    if let commitAuthority {
                        try commitAuthority {}
                    } else {
                        try await revalidateAuthority?()
                    }
                    try requireCurrent()
                    try Task.checkCancellation()
                }
                _ = try await materializer.commit(preparation)
                ownershipCommitted = true
            }
            let links = scope.linkExecution
            let previousCanonicalLocation = links?.canonicalOversightLocationProjection(forTabID: session.tabID)
            let previousLocation: OversightLocationSnapshot? = if previousCanonicalLocation == nil, let location = presentation?.location {
                await location(session.tabID)
            } else {
                nil
            }
            try await revalidate()
            try Task.checkCancellation()
            guard !executionRootsChanged || !session.runState.isActive else { throw TransitionError.stale }
            let publish: @AgentSessionActor () throws -> Void = {
                try requireCurrent()
                try Task.checkCancellation()
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(desiredBindings)
                session.worktreeBindings = desiredBindings
            }
            if let commitAuthority { try commitAuthority(publish) } else { try publish() }
            bindingsPublished = true
            session.isDirty = true
            scope.persistence.scheduleSave(for: session)
            invalidateChangedLocation(previousCanonicalLocation, tabID: session.tabID)
            afterCommit?()
            let change = WorktreeBindingsChange(
                tabID: session.tabID,
                sessionID: session.activeAgentSessionID,
                bindingSummaries: desiredBindings.worktreeBindingSummaries
            )
            await presentation?.bindingsChanged(change, previousLocation)
            if requiresAcknowledgedSave {
                switch await saveOrigin() {
                case .success:
                    guard command.writer.isCurrent, session.worktreeBindings == desiredBindings else {
                        throw PartialTransition(writer: command.identity, bindingsPublished: true, providerRetired: providerContextInvalidated, recoverySaved: true, detail: "The binding save completed, but its writer changed before acknowledgement.")
                    }
                case let .failure(failure):
                    throw PartialTransition(writer: command.identity, bindingsPublished: true, providerRetired: providerContextInvalidated, recoverySaved: false, detail: failure.message)
                }
            }
            await releaseGateAndNotify()
            // Return the committed value, never fields from a tab's later occupant.
            return desiredBindings
        } catch {
            if !providerContextInvalidated, let handoffRollback, ownsOrigin(),
               session.pendingHandoff == handoffRollback.staged
            {
                session.pendingHandoff = handoffRollback.previous
                session.isDirty = true
                _ = await saveOrigin()
                if command.writer.isCurrent { scope.persistence.scheduleSave(for: session) }
            }
            if !ownershipCommitted, let materializer, let preparation {
                await materializer.abort(preparation)
            } else if executionRootsChanged, ownershipCommitted, !bindingsPublished, let materializer, let preparation,
                      !preparation.ownership.reusesInstalledOwnership
            {
                // Token-qualified cleanup does not require today's writer and cannot release a
                // successor's installation. The old bindings rematerialize on demand. Same-root
                // metadata edits retain ownership: their old provider may still be executing there.
                await materializer.release(ifOwnedBy: preparation.ownership.token)
            }
            if let partial = error as? PartialTransition { throw partial }
            if providerContextInvalidated || bindingsPublished {
                var saved = false
                var detail: String = if let hostError = error as? SessionAdminHostError, case .authorityEnded = hostError {
                    "Delegated authority ended after provider retirement; the binding was not published."
                } else {
                    error.localizedDescription
                }
                if !bindingsPublished, ownsOrigin(), session.worktreeBindings == previousBindings {
                    detail = "The worktree switch did not apply. The previous execution binding is unchanged, but its provider runtime was retired. The next user message will restart at the previous location using the retained handoff; no turn was replayed. Cause: \(detail)"
                    session.appendItem(.system(detail, sequenceIndex: session.nextSequenceIndex))
                    session.isDirty = true
                    await presentation?.recoveryChanged()
                    if case .success = await saveOrigin() { saved = true }
                    if !saved, command.writer.isCurrent { scope.persistence.scheduleSave(for: session) }
                }
                await releaseGateAndNotify()
                throw PartialTransition(writer: command.identity, bindingsPublished: bindingsPublished, providerRetired: providerContextInvalidated, recoverySaved: saved, detail: detail, cause: error)
            }
            await releaseGateAndNotify()
            if MCPDomainMutationCommitContext.controller != nil, error is MCPError {
                throw DomainMutationRefusedBeforeEffects(error)
            }
            throw error
        }
    }

    private func invalidateChangedLocation(_ before: AgentSessionLinkLocationProjection?, tabID: UUID) {
        guard let before, let after = scope?.linkExecution?.canonicalOversightLocationProjection(forTabID: tabID),
              before.endpoint == after.endpoint, before.label != after.label else { return }
        AgentSessionLinkLocationInvalidationSink.locationChanged(forExactTargetEndpoints: [after.endpoint])
    }

    @discardableResult
    func commitBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        to session: AgentTabSession
    ) -> CommitBindingsResult? {
        let previous = session.worktreeBindings
        guard previous != bindings else { return nil }
        let location = scope?.linkExecution?.canonicalOversightLocationProjection(forTabID: session.tabID)
        session.worktreeBindings = bindings
        invalidateChangedLocation(location, tabID: session.tabID)
        session.isDirty = true
        scope?.persistence.scheduleSave(for: session)
        return CommitBindingsResult(
            previousBindings: previous,
            change: WorktreeBindingsChange(
                tabID: session.tabID,
                sessionID: session.activeAgentSessionID,
                bindingSummaries: bindings.worktreeBindingSummaries
            )
        )
    }

    func recordInAppGitBranchSwitch(
        tabID: UUID,
        isPrimaryRoot: Bool,
        candidatePaths: [String],
        branch: String,
        head: String?,
        noteText: String,
        activeRunAtSwitchStart: Bool
    ) -> InAppGitBranchSwitchOutcome? {
        guard let session = scope?.sessions[tabID] else { return nil }
        let update = Self.updatedWorktreeBindingsAfterBranchSwitch(
            session.worktreeBindings,
            switchedCheckoutCandidatePaths: candidatePaths,
            branch: branch,
            head: head
        )
        if update.didUpdate {
            session.worktreeBindings = update.bindings
            session.isDirty = true
        }
        let switchedCheckoutIsRelevant = Self.branchSwitchIsProviderContextRelevant(
            worktreeBindings: session.worktreeBindings,
            switchedCheckoutCandidatePaths: candidatePaths,
            isPrimaryRoot: isPrimaryRoot,
            didUpdateMatchingWorktreeBinding: update.didUpdate
        )
        let shouldAppendNote = switchedCheckoutIsRelevant && (session.deservesProviderVisibleBranchSwitchNote || activeRunAtSwitchStart)
        if shouldAppendNote {
            session.appendItem(.system(noteText))
        } else if update.didUpdate {
            session.isDirty = true
        }
        if shouldAppendNote || update.didUpdate {
            scope?.persistence.scheduleSave(for: session)
        }
        return InAppGitBranchSwitchOutcome(
            didUpdateBinding: update.didUpdate,
            didAppendNote: shouldAppendNote,
            change: WorktreeBindingsChange(
                tabID: session.tabID,
                sessionID: session.activeAgentSessionID,
                bindingSummaries: session.worktreeBindings.worktreeBindingSummaries
            )
        )
    }

    private static func resolvedWorktreeIndicator(
        for summary: AgentSessionWorktreeBindingSummary,
        sessionSettings: AgentSessionSettingsSnapshot = GlobalSettingsStore.sharedSessionSettings()
    ) -> AgentWorktreeIndicator {
        let resolvedIdentity = sessionSettings.resolvedWorktreeVisualIdentity(
            repositoryID: summary.repositoryID,
            worktreeID: summary.worktreeID,
            fallbackLabel: summary.visualLabel
        )
        let trimmed = summary.worktreeRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var isDirectory: ObjCBool = false
        let isAvailable = !trimmed.isEmpty
            && FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDirectory)
            && isDirectory.boolValue
        return AgentWorktreeIndicator.make(
            summary: summary,
            resolvedIdentity: resolvedIdentity,
            isAvailable: isAvailable
        )
    }

    func primaryExecutionWorktreeIndicator(
        forTabID tabID: UUID,
        fallbackWorkspacePath: String?,
        fallbackSummaries: [AgentSessionWorktreeBindingSummary]
    ) -> AgentWorktreeIndicator? {
        let sessionSettings = GlobalSettingsStore.sharedSessionSettings()
        if let session = scope?.sessions[tabID],
           let binding = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
               in: session.worktreeBindings,
               fallbackWorkspacePath: fallbackWorkspacePath
           )
        {
            return Self.resolvedWorktreeIndicator(for: binding.summary, sessionSettings: sessionSettings)
        }
        let indicators = fallbackSummaries.map { Self.resolvedWorktreeIndicator(for: $0, sessionSettings: sessionSettings) }
        let primaryWorkspacePath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(fallbackWorkspacePath)
        return primaryWorkspacePath.flatMap { primaryPath in
            indicators.first { AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) == primaryPath }
        } ?? (primaryWorkspacePath == nil && indicators.count == 1 ? indicators[0] : nil)
    }

    struct ExecutionDestinationIdentity: Equatable, Sendable {
        let repositoryID: String?
        let worktreeID: String?
        let path: String?
    }

    nonisolated static func executionRootMappings(
        _ bindings: [AgentSessionWorktreeBinding]
    ) -> [String: ExecutionDestinationIdentity] {
        bindings.reduce(into: [:]) { mappings, binding in
            let logical = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) ?? binding.logicalRootPath
            mappings[logical] = ExecutionDestinationIdentity(
                repositoryID: binding.repositoryID,
                worktreeID: binding.worktreeID,
                path: AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.worktreeRootPath) ?? binding.worktreeRootPath
            )
        }
    }

    nonisolated static func branchSwitchIsProviderContextRelevant(
        worktreeBindings: [AgentSessionWorktreeBinding],
        switchedCheckoutCandidatePaths: [String],
        isPrimaryRoot: Bool,
        didUpdateMatchingWorktreeBinding: Bool
    ) -> Bool {
        if didUpdateMatchingWorktreeBinding { return true }
        let candidateIdentities = Set(switchedCheckoutCandidatePaths.compactMap(CheckoutPathIdentity.init))
        guard !candidateIdentities.isEmpty else { return false }
        guard !worktreeBindings.isEmpty else { return isPrimaryRoot }

        let boundWorktreeIdentities = Set(worktreeBindings.compactMap { CheckoutPathIdentity($0.worktreeRootPath) })
        if !candidateIdentities.isDisjoint(with: boundWorktreeIdentities) { return true }

        let boundLogicalIdentities = Set(worktreeBindings.compactMap { CheckoutPathIdentity($0.logicalRootPath) })
        if !candidateIdentities.isDisjoint(with: boundLogicalIdentities) { return false }

        return isPrimaryRoot
    }

    nonisolated static func updatedWorktreeBindingsAfterBranchSwitch(
        _ bindings: [AgentSessionWorktreeBinding],
        switchedCheckoutCandidatePaths: [String],
        branch: String?,
        head: String?
    ) -> (bindings: [AgentSessionWorktreeBinding], didUpdate: Bool) {
        guard !bindings.isEmpty else { return (bindings, false) }
        let candidateIdentities = Set(switchedCheckoutCandidatePaths.compactMap(CheckoutPathIdentity.init))
        guard !candidateIdentities.isEmpty else { return (bindings, false) }

        var didUpdate = false
        let updatedBindings = bindings.map { binding in
            guard let bindingIdentity = CheckoutPathIdentity(binding.worktreeRootPath),
                  candidateIdentities.contains(bindingIdentity)
            else { return binding }
            let updated = binding.updatingCheckout(branch: branch, head: head)
            if updated != binding {
                didUpdate = true
            }
            return updated
        }
        return (updatedBindings, didUpdate)
    }

    static func changesExecutionRoots(
        from previous: [AgentSessionWorktreeBinding], to desired: [AgentSessionWorktreeBinding], fallbackWorkspacePath: String?
    ) -> Bool {
        func primary(_ bindings: [AgentSessionWorktreeBinding]) -> [String?] {
            let binding = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(in: bindings, fallbackWorkspacePath: fallbackWorkspacePath)
            return [
                binding?.repositoryID,
                binding?.worktreeID,
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding?.worktreeRootPath)
                    ?? AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(fallbackWorkspacePath)
            ]
        }
        func mappings(_ bindings: [AgentSessionWorktreeBinding]) -> [String: [String]] {
            bindings.reduce(into: [:]) { result, binding in
                let key = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) ?? binding.logicalRootPath
                result[key] = [
                    binding.repositoryID,
                    binding.worktreeID,
                    AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.worktreeRootPath) ?? binding.worktreeRootPath
                ]
            }
        }
        return primary(previous) != primary(desired) || mappings(previous) != mappings(desired)
    }

    static func requireIdle(_ session: AgentTabSession, ownsExecutionLocationGate: Bool = false) throws {
        guard !session.runState.isActive, session.activeRunLiveness == nil, session.agentTask == nil,
              !session.terminalCommitInProgress, !session.bindingTransitionInProgress,
              !session.isComposerSubmissionInFlight, !session.isPreparingInitialWorktree,
              ownsExecutionLocationGate || !session.isChangingExecutionLocation,
              !session.mcpFollowUpRunPending, session.pendingSupersedingTurnCompletions == 0,
              session.pendingInstructions.isEmpty, session.pendingClaudeSteeringInstructions.isEmpty,
              session.pendingACPSteeringInstructions.isEmpty, session.claudeSteeringFlushTask == nil,
              session.acpSteeringFlushTask == nil, session.codexNativeToolLiveness.inFlight.isEmpty,
              session.oversight.pendingAutoWake == nil, !session.selfCompactState.blocksOverseerDelivery,
              !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
              !session.isSettlingACPBackgroundCompaction, !session.hasBindingBlockingInteraction
        else {
            throw MCPError.invalidParams("Wait until this Agent session is idle with no queued work or pending interactions before changing its execution worktree. The current turn is not migrated or replayed.")
        }
    }

    static func requireIdleProvider(_ session: AgentTabSession) async throws {
        let claudeController = session.claudeController
        let acpController = session.acpController
        let codexController = session.codexController
        if let controller = claudeController, await controller.hasTurnInFlight {
            throw MCPError.invalidParams("The Claude runtime still has a turn in flight. Wait for it to settle before switching worktrees.")
        }
        if let controller = acpController, await controller.hasExecutionInFlight {
            throw MCPError.invalidParams("The ACP runtime still has execution in flight. Wait for it to settle before switching worktrees.")
        }
        if let controller = codexController {
            let isIdle: Bool
            do { isIdle = try await controller.isVerifiedIdle(timeout: 2) }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw MCPError.invalidParams("Could not verify that the Codex runtime is idle. Its execution binding and runtime were not changed. Wait for it to settle and inspect the session before retrying. \(error.localizedDescription)")
            }
            guard isIdle else {
                throw MCPError.invalidParams("The Codex runtime still has a turn or native tool in flight. Wait for it to settle before switching worktrees.")
            }
        }
        guard session.claudeController === claudeController, session.acpController === acpController,
              session.codexController === codexController else { throw TransitionError.stale }
        try Task.checkCancellation()
    }
}
