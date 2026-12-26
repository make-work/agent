import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

extension AgentModeViewModel {
    // MARK: - Draft Text Management

    func restoreComposerDraft(
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentModeRunService.DraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil
    ) {
        let host = runtimeHost
        let onPublish: @Sendable (UUID, String, AgentComposerDraftRestorationEvent) -> Void = { [weak self] tabID, previousText, event in
            Task { @MainActor [weak self] in
                self?.publishDraftTextChange(tabID: tabID, previousText: previousText, session: nil)
                self?.publishDraftRestoration(event)
            }
        }
        host.w25EnqueueDraftOp { host in
            host.w25RestoreComposerDraft(
                tabID: tabID,
                text: text,
                message: message,
                strategy: strategy,
                operation: operation,
                publish: onPublish
            )
        }
    }

    /// With `chat`, the text is written only while the tab still holds that chat.
    func restoreComposerDraftAsync(
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentModeRunService.DraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil,
        onlyIn chat: (sessionID: UUID, workspaceID: UUID)? = nil
    ) async {
        let host = runtimeHost
        await host.w25DrainPendingDraftOps()
        await host.w25RestoreComposerDraft(tabID: tabID, text: text, message: message, strategy: strategy, operation: operation, onlyIn: chat) { tabID, previousText, event in
            Task { @MainActor [weak self] in
                self?.publishDraftTextChange(tabID: tabID, previousText: previousText, session: nil)
                self?.publishDraftRestoration(event)
            }
        }
    }

    /// Restores the full composer state for a manual submission that was
    /// rejected before provider dispatch: draft text, image attachments,
    /// tagged-file attachments, and the selected workflow.
    ///
    /// Restores never displace newer user choices: attachments and tagged
    /// files are prepended only when not already pending, and the workflow is
    /// restored only when the user has not selected another one since the
    /// rejected submission. The rejected draft text is composed above any
    /// newer typing here (with `.replaceAlways` delivery) so back-to-back
    /// rejections each restore exactly once even when restoration events
    /// coalesce in the UI.
    @discardableResult
    func restoreRejectedManualSubmissionComposerState(
        tabID: UUID,
        session: TabSession,
        draftText: String,
        attachments: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment],
        selectedWorkflow workflow: AgentWorkflowDefinition?,
        selectedWorkflowMutationGeneration: UInt64?,
        message: String,
        scope: AgentSessionRuntimeStore.Scope? = nil
    ) async -> Bool {
        let host = runtimeHost
        return await host.w25RestoreRejectedManualSubmissionComposerState(
            tabID: tabID, session: session, draftText: draftText, attachments: attachments, taggedFiles: taggedFiles,
            workflow: workflow, workflowMutationGeneration: selectedWorkflowMutationGeneration, message: message, originalScope: scope
        ) { [weak self] workflow in
            Task { @MainActor [weak self] in
                if let self, runtimeHost === host, tabID == currentTabID { selectedWorkflow = workflow }
            }
        }
    }

    /// Store an editor draft. Only the caller's applied sequence is acknowledged;
    /// still-pending fragments are composed into storage so a tab switch cannot
    /// overwrite a recovery that has not reached the editor yet.
    func storeDraftText(for tabID: UUID, _ text: String, acknowledgingThrough sequence: UInt64 = 0) {
        let host = runtimeHost
        host.w25SetOptimisticDraft(.init(text: text, restorationSequence: sequence), for: tabID)
        let onDraftTextChange: @Sendable (UUID, String) -> Void = { [weak self] tabID, previousText in
            Task { @MainActor [weak self] in
                self?.publishDraftTextChange(tabID: tabID, previousText: previousText, session: nil)
            }
        }
        host.w25EnqueueDraftOp { host in
            host.w25StoreDraftText(
                tabID: tabID,
                text: text,
                acknowledgingThrough: sequence,
                publish: onDraftTextChange
            )
        }
    }

    /// Keeps this workspace's unsent text and shows what was saved.
    @discardableResult
    func openUnsentText(for owner: SessionIndexOwner) -> Task<Void, Never>? {
        guard sessionIndexStore.isOwnerCurrent(owner) else { return nil }
        let host = runtimeHost
        let workflowsByID = Dictionary(uniqueKeysWithValues: workflowStore.allWorkflows.map { ($0.id, $0) })
        return Task { [weak self] in
            guard self?.sessionIndexStore.isOwnerCurrent(owner) == true, self?.runtimeHost === host else { return }
            await host.w25OpenUnsentText(workspaceID: owner.workspaceID, workflowsByID: workflowsByID)
            // The selected tab may need a session to show restored text.
            guard let self, sessionIndexStore.isOwnerCurrent(owner), runtimeHost === host, let tabID = currentTabID,
                  explicitActiveSessionID(for: tabID) == nil, await host.w25HasUnshownDraftText(for: tabID),
                  sessionIndexStore.isOwnerCurrent(owner), runtimeHost === host, currentTabID == tabID,
                  explicitActiveSessionID(for: tabID) == nil else { return }
            onTabChanged(tabID)
        }
    }

    func publishDraftRestoration(_ event: AgentComposerDraftRestorationEvent) {
        draftRestorationEvent = event
        syncComposerUIState()
    }

    func publishDraftTextChange(tabID: UUID, previousText: String, session: TabSession?) {
        let text = runtimeHost.w25CachedDraftText(for: tabID)
        // Live writes already preserve equal Strings; pending storage can replace the bytes.
        let unchanged = session == nil ? previousText.utf8.elementsEqual(text.utf8) : previousText == text
        guard !unchanged else { return }
        let previousStagedSlashCommand = stagedSlashCommandProps(tabID: tabID, draftTextOverride: previousText)
        let nextStagedSlashCommand = stagedSlashCommandProps(tabID: tabID)
        if tabID == currentTabID, previousStagedSlashCommand != nextStagedSlashCommand {
            syncComposerUIState(tabID: tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        if let resolved = session ?? sessions[tabID] {
            providerSwitchPreviewDidChange(resolved)
        }
    }

    func stagedSlashCommandProps(
        tabID: UUID?,
        draftTextOverride: String? = nil
    ) -> AgentStagedSlashCommandProps? {
        #if DEBUG
            test_stagedSlashCommandPropsCallCount += 1
        #endif
        guard let tabID,
              CodexGoalSupport.isEnabled
        else { return nil }
        // Presentation reads must not recreate a runtime while its saved carrier is retiring.
        let entry = sessionDirectory.entry(scopeID: runtimeSessionStore.id, tabID: tabID)
        // The directory batches provider changes and does not yet carry workflow selection.
        let liveSnapshot = runtimeHost.w25_cachedTabSnapshot(for: tabID)
        let targetAgent = liveSnapshot?.selectedAgent ?? entry.flatMap { AgentProviderKind(rawValue: $0.agentKindRaw) }
            ?? (tabID == currentTabID ? selectedAgent : nil)
        guard targetAgent == .codexExec else { return nil }
        let draftText = draftTextOverride ?? runtimeHost.w25CachedDraftText(for: tabID)
        guard let token = AgentSessionProviderInputRuntime.extractSlashSkillTokens(from: draftText).first else { return nil }
        let normalizedName = token.name.lowercased()
        guard normalizedName == CodexNativeSlashCommand.goal.rawValue else { return nil }
        let argumentsText = (draftText as NSString)
            .substring(with: token.argumentsRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let action = CodexGoalSlashPolicy.goalSlashAction(from: argumentsText)
        let selectedWorkflow = liveSnapshot?.pendingUserTurnState.workflow ?? (tabID == currentTabID ? selectedWorkflow : nil)
        let goalAction: AgentStagedSlashCommandProps.GoalAction = switch action {
        case .show:
            .show
        case .clear:
            .clear
        case .pause:
            .pause
        case .resume:
            .resume
        case .setObjective:
            .setObjective
        }
        return AgentStagedSlashCommandProps(
            kind: .codexGoal,
            displayText: "/goal",
            action: goalAction,
            selectedWorkflowName: selectedWorkflow?.displayName,
            appliesSelectedWorkflowContext: selectedWorkflow != nil && goalAction == .setObjective
        )
    }

    private static var attachmentIntakeTail: Task<Void, Never>?

    #if DEBUG
        static var attachmentIntakeDidImportForTesting: (@MainActor (UUID) async -> Void)?
    #endif

    /// Imports `urls` as pending attachments. File admission, copy, content probe and identity hash run off
    /// the main actor, and intakes run one at a time so a second drop dedups against the first. The
    /// returned task finishes once every file has been attached or refused; callers that delete
    /// temporary sources must wait for it. UI callers supply a live admission check so a queued or
    /// completed import cannot publish after the composer changes ownership.
    @discardableResult
    func attachFiles(
        tabID: UUID,
        urls: [URL],
        failures: [AgentAttachmentFailure] = [],
        completion: (@MainActor (Bool) -> Void)? = nil,
        admission: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never> {
        startAttachmentIntake(tabID: tabID, urls: urls, failures: failures, completion: completion, admission: admission)
    }

    private func startAttachmentIntake(
        tabID: UUID, urls: [URL], failures: [AgentAttachmentFailure],
        completion: (@MainActor (Bool) -> Void)? = nil,
        admission: @escaping @MainActor () -> Bool,
        preparedFence: AgentSessionRuntimeHost.W25AttachmentIntakeFence? = nil
    ) -> Task<Void, Never> {
        guard admission() else {
            completion?(false)
            return Task {}
        }
        let failureMessages = failures.map(AgentSessionRuntimeHost.w25AttachmentFailureMessage)
        guard !urls.isEmpty else {
            let reportTask = reportAttachmentFailures(tabID: tabID, messages: failureMessages)
            return Task {
                await reportTask.value
                completion?(false)
            }
        }
        guard let workspaceDirectory = attachmentWorkspaceDirectoryURL() else {
            let reportTask = reportAttachmentFailures(tabID: tabID, messages: failureMessages + ["Attachments require an active workspace."])
            return Task {
                await reportTask.value
                completion?(false)
            }
        }

        let host = runtimeHost
        let previousIntake = Self.attachmentIntakeTail
        let store = attachmentStore
        // Protect the tab immediately, including the gap before the runtime acquires its hold.
        let original = sessions[tabID]
        pendingFileIntakesByTabID[tabID, default: 0] += 1
        let intake = Task { [weak self] in
            defer {
                if let self, let count = pendingFileIntakesByTabID[tabID] {
                    pendingFileIntakesByTabID[tabID] = count > 1 ? count - 1 : nil
                }
            }
            if original == nil, preparedFence == nil, let self, runtimeHost === host {
                _ = await session(for: tabID)
            }
            guard let hold = await host.w25AcquireAttachmentIntakeHold(tabID: tabID, original: original, preparedFence: preparedFence) else {
                completion?(false)
                return
            }
            let succeeded = await host.w25BeginAttachmentIntake(
                tabID: tabID, hold: hold, requiresImages: preparedFence != nil,
                previousIntake: previousIntake, store: store, workspaceDirectory: workspaceDirectory, failures: failures,
                admission: { [weak self] in
                    await self?.w25AttachmentIntakeAdmission(
                        host: host, tabID: tabID, workspaceDirectory: workspaceDirectory, admission: admission
                    ) ?? (false, false, .claudeCode)
                },
                importFiles: { pending in
                    let outcome = await Task.detached(priority: .userInitiated) {
                        Self.importAttachments(urls: urls, pending: pending, store: store, workspaceDirectory: workspaceDirectory)
                    }.value
                    #if DEBUG
                        await Self.attachmentIntakeDidImportForTesting?(tabID)
                    #endif
                    return outcome
                },
                refreshNotice: { [weak self] tabID in await self?.refreshAttachmentNotice(tabID: tabID) }
            )
            completion?(succeeded)
        }
        Self.attachmentIntakeTail = intake
        return intake
    }

    private func w25AttachmentIntakeAdmission(
        host: AgentSessionRuntimeHost, tabID: UUID, workspaceDirectory: URL, admission: () -> Bool
    ) -> (allowed: Bool, composeTabExists: Bool, fallbackAgent: AgentProviderKind) {
        (
            runtimeHost === host && admission() && attachmentWorkspaceDirectoryURL() == workspaceDirectory,
            workspaceManager?.composeTab(with: tabID) != nil,
            selectedAgent
        )
    }

    func reportAttachmentFailures(tabID: UUID, _ failures: [AgentAttachmentFailure]) {
        _ = reportAttachmentFailures(tabID: tabID, messages: failures.map(AgentSessionRuntimeHost.w25AttachmentFailureMessage))
    }

    @discardableResult
    private func reportAttachmentFailures(tabID: UUID, messages: [String]) -> Task<Void, Never> {
        let host = runtimeHost
        return Task { @MainActor [weak self] in
            guard let self, runtimeHost === host else { return }
            let liveSession = await session(for: tabID)
            await host.w25PublishAttachmentFailures(messages, session: liveSession) {
                Task { @MainActor [weak self] in
                    self?.refreshAttachmentNotice(tabID: tabID)
                }
            }
            if !messages.isEmpty {
                refreshAttachmentNotice(tabID: tabID)
            }
        }
    }

    private func refreshAttachmentNotice(tabID: UUID) {
        if tabID == currentTabID { syncComposerUIState(tabID: tabID) }
    }

    private nonisolated static func importAttachments(
        urls: [URL],
        pending: [AgentFileAttachment],
        store: AgentAttachmentStore,
        workspaceDirectory: URL
    ) -> AgentAttachmentIntakeOutcome {
        var seenSourcePaths: Set<String> = []
        var seenIdentities: Set<AgentAttachmentStore.Identity> = []
        for attachment in pending {
            guard case let .localFile(path) = attachment.source else { continue }
            let fileURL = URL(fileURLWithPath: path).standardizedFileURL
            seenSourcePaths.insert(fileURL.path)
            if let identity = store.identity(of: fileURL, fileName: attachment.facts.fileName) {
                seenIdentities.insert(identity)
            }
        }

        var outcome = AgentAttachmentIntakeOutcome(imported: [], failures: [])
        for sourceURL in urls {
            let standardizedSourceURL = sourceURL.standardizedFileURL
            let displayName = standardizedSourceURL.lastPathComponent.isEmpty ? "file" : standardizedSourceURL.lastPathComponent
            if seenSourcePaths.contains(standardizedSourceURL.path) {
                outcome.failures.append(AgentAttachmentFailure(fileName: displayName, reason: "it is already attached."))
                continue
            }
            do {
                let admitted = try store.admit(sourceURL: standardizedSourceURL)
                let identity = store.identity(of: admitted.url, fileName: admitted.url.lastPathComponent)
                if let identity, seenIdentities.contains(identity) {
                    outcome.failures.append(AgentAttachmentFailure(fileName: displayName, reason: "it is already attached."))
                    continue
                }
                let result = try store.importFile(sourceURL: admitted.url, workspaceDirectory: workspaceDirectory)
                seenSourcePaths.insert(standardizedSourceURL.path)
                if let identity {
                    seenIdentities.insert(identity)
                }
                outcome.imported.append(result.attachment)
            } catch {
                outcome.failures.append(AgentAttachmentFailure(fileName: displayName, reason: error.localizedDescription))
            }
        }
        return outcome
    }

    // MARK: - Attach Guard

    /// The rule shared by the attach button, paste, and drop for `tabID`'s session.
    func imageAttachmentBlockReason(tabID: UUID?) -> AgentImageAttachmentBlockReason? {
        let entry = tabID.flatMap { sessionDirectory.entry(scopeID: runtimeSessionStore.id, tabID: $0) }
        let agent = tabID.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0)?.selectedAgent }
            ?? entry.flatMap { AgentProviderKind(rawValue: $0.agentKindRaw) } ?? selectedAgent
        return AgentSessionRuntimeHost.w25ImageAttachmentBlockReason(tabID: tabID, agent: agent)
    }

    /// Capture the drop's live owner before asynchronous item providers load. Switching tabs is
    /// allowed; replacing its session, rebinding it, or switching workspaces invalidates the intake.
    func prepareAttachmentIntake(tabID: UUID) -> ([URL], [AgentAttachmentFailure]) async -> Void {
        prepareAttachmentIntake(tabID: tabID, allowCreatingSession: false, admission: { true }) ?? { _, _ in }
    }

    func prepareAttachmentIntake(
        tabID: UUID,
        allowCreatingSession: Bool,
        admission: @escaping @MainActor () -> Bool
    ) -> (([URL], [AgentAttachmentFailure]) async -> Void)? {
        guard admission() else { return nil }
        let workspaceID = workspaceManager?.activeWorkspaceID
        let workspaceDirectory = attachmentWorkspaceDirectoryURL()
        let preparation: AgentSessionRuntimeHost.W25AttachmentIntakePreparation = if let snap = runtimeHost.w25_cachedTabSnapshot(for: tabID) {
            if !snap.bindingTransitionInProgress, snap.activeComposerSubmitAttemptID == nil {
                .ready(.init(
                    identity: snap.sessionObjectID,
                    tabID: snap.tabID,
                    sessionID: snap.persistentBinding?.sessionID,
                    workspaceID: snap.persistentBinding?.workspaceID,
                    bindingGeneration: snap.persistentBinding?.generation,
                    generation: snap.bindingTransitionGeneration
                ))
            } else {
                .blocked
            }
        } else {
            .missing
        }
        switch preparation {
        case .missing:
            guard allowCreatingSession, tabID == currentTabID else { return nil }
            return { [weak self] urls, failures in
                guard let self, !urls.isEmpty, admission(), tabID == currentTabID else { return }
                let host = runtimeHost
                guard case .missing = await host.w25AllowsAttachmentIntake(tabID: tabID),
                      runtimeHost === host, tabID == currentTabID, admission(),
                      workspaceManager?.activeWorkspaceID == workspaceID,
                      attachmentWorkspaceDirectoryURL() == workspaceDirectory else { return }
                _ = await session(for: tabID)
                await attachImagesIfAllowed(tabID: tabID, urls: urls, failures: failures, admission: admission)
            }
        case .blocked:
            return nil
        case let .ready(fence):
            let host = runtimeHost
            return { [weak self] urls, failures in
                guard let self, runtimeHost === host else { return }
                _ = await attachPreparedImages(tabID: tabID, urls: urls, failures: failures, fence: fence, admission: { [weak self] in
                    guard let self else { return false }
                    return runtimeHost === host && workspaceManager?.activeWorkspaceID == workspaceID
                        && attachmentWorkspaceDirectoryURL() == workspaceDirectory && admission()
                })
            }
        }
    }

    func allowsAttachmentIntake(_ session: TabSession) async -> Bool {
        await runtimeHost.w25AllowsAttachmentIntake(session)
    }

    /// Paste and drop entry point: attaches when the guard allows it, otherwise explains why not.
    @discardableResult
    func attachImagesIfAllowed(
        tabID: UUID,
        urls: [URL],
        failures: [AgentAttachmentFailure] = [],
        admission: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard !urls.isEmpty || !failures.isEmpty, admission() else { return false }
        let host = runtimeHost
        var preparation = await host.w25AllowsAttachmentIntake(tabID: tabID)
        if case .missing = preparation {
            // A delayed intake must not recreate a tab removed while its files loaded.
            guard runtimeHost === host, admission(), workspaceManager?.composeTab(with: tabID) != nil else { return false }
            _ = await session(for: tabID)
            preparation = await host.w25AllowsAttachmentIntake(tabID: tabID)
        }
        guard runtimeHost === host, case let .ready(fence) = preparation else { return false }
        return await attachPreparedImages(tabID: tabID, urls: urls, failures: failures, fence: fence, admission: admission)
    }

    private func attachPreparedImages(
        tabID: UUID, urls: [URL], failures: [AgentAttachmentFailure], fence: AgentSessionRuntimeHost.W25AttachmentIntakeFence,
        admission: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard !urls.isEmpty || !failures.isEmpty, admission() else { return false }
        let host = runtimeHost
        let reason = await host.w25ImageAttachmentBlockReason(tabID: tabID, fallbackAgent: selectedAgent)
        guard await host.w25AcceptsAttachments(tabID: tabID, fence: fence, composeTabExists: workspaceManager?.composeTab(with: tabID) != nil),
              runtimeHost === host, admission() else { return false }
        if let reason {
            if await host.w25PublishAttachmentBlockReason(tabID: tabID, fence: fence, reason: reason) {
                refreshAttachmentNotice(tabID: tabID)
            }
            return false
        }
        await startAttachmentIntake(tabID: tabID, urls: urls, failures: failures, admission: admission, preparedFence: fence).value
        return true
    }

    func acknowledgeAttachmentNotice(_ notice: AgentImageAttachmentNoticeProps, session: TabSession) {
        let host = runtimeHost
        Task { [weak self] in
            await host.w25AcknowledgeAttachmentNotice(notice, session: session) {
                Task { @MainActor [weak self] in
                    self?.refreshAttachmentNotice(tabID: notice.tabID)
                }
            }
        }
    }

    func removePendingFileAttachment(tabID: UUID, attachmentID: UUID) {
        editDraftFiles(tabID: tabID) { host, session in
            host.w25RemovePendingFileAttachment(tabID: tabID, attachmentID: attachmentID, session: session)
        }
    }

    func clearPendingFileAttachments(tabID: UUID) {
        let host = runtimeHost
        Task { [weak self] in
            guard let self, runtimeHost === host else { return }
            let liveSession = await session(for: tabID)
            await host.w25ClearPendingFileAttachments(tabID: tabID, session: liveSession)
        }
    }

    /// File changes take their turn in the draft order, so a message gets exactly the files it had when it was sent.
    private func editDraftFiles(
        tabID: UUID, _ edit: @escaping @AgentSessionActor @Sendable (AgentSessionRuntimeHost, TabSession) -> Void
    ) {
        let host = runtimeHost
        guard sessions[tabID] == nil else {
            host.w25EnqueueDraftOp { host in
                if let session = host.scope.sessions[tabID] {
                    edit(host, session)
                }
            }
            return
        }
        Task { [weak self] in
            guard let self, runtimeHost === host else { return }
            let liveSession = await session(for: tabID)
            await edit(host, liveSession)
        }
    }

    func addPendingTaggedFile(tabID: UUID, relativePath: String, displayName: String? = nil) {
        editDraftFiles(tabID: tabID) { host, session in
            host.w25AddPendingTaggedFile(relativePath: relativePath, displayName: displayName, session: session)
        }
    }

    func commitPendingTaggedFile(tabID: UUID, relativePath: String, displayName: String? = nil) {
        let normalizedPath = AgentSessionProviderInputRuntime.unescapeTaggedPath(relativePath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else { return }
        addPendingTaggedFile(tabID: tabID, relativePath: normalizedPath, displayName: displayName)
        Task { [weak self] in
            await self?.promoteSelectionPathsToFullContext(tabID: tabID, rawPaths: [normalizedPath])
        }
    }

    func removePendingTaggedFile(tabID: UUID, attachmentID: UUID) {
        editDraftFiles(tabID: tabID) { host, session in
            host.w25RemovePendingTaggedFile(tabID: tabID, attachmentID: attachmentID, session: session)
        }
    }

    func syncPendingTaggedFilesFromDraft(tabID: UUID, text: String) {
        let host = runtimeHost
        Task { [weak self] in
            guard let self, runtimeHost === host else { return }
            let liveSession = await session(for: tabID)
            await host.w25SyncPendingTaggedFilesFromDraft(tabID: tabID, text: text, session: liveSession)
        }
    }

    private func attachmentWorkspaceDirectoryURL() -> URL? {
        attachmentWorkspaceDirectoryProvider()?.standardizedFileURL
    }

    func attachmentLocation(for session: TabSession) async -> AgentSessionAttachmentLocation? {
        let workspaceDirectory = attachmentWorkspaceDirectoryURL()
        let rootOverride = sessionAttachmentsRootOverride
        return await runtimeHost.w25AttachmentLocation(
            session: session, workspaceDirectory: workspaceDirectory, retainedRootOverride: rootOverride,
            workspaceLocation: { [weak self] workspaceID in
                await MainActor.run { self?.attachmentWorkspaceLocation(workspaceID: workspaceID) ?? (nil, nil) }
            }
        )
    }

    private func attachmentWorkspaceLocation(workspaceID: UUID?) -> (URL?, WorkspaceSessionLocation?) {
        let workspace: WorkspaceModel?
        if let workspaceID {
            guard let bound = workspaceManager?.workspace(withID: workspaceID) else { return (nil, nil) }
            workspace = bound
        } else {
            workspace = workspaceManager?.activeWorkspace
        }
        return (
            sessionAttachmentsRootURL(for: workspace),
            workspace.map { WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL()) }
        )
    }

    // MARK: - Session Attachment Retention

    /// `<workspace>/AgentSessions/attachments` for `workspace` (the active workspace when `nil`), or
    /// `nil` when sessions are not persisted.
    func sessionAttachmentsRootURL(for workspace: WorkspaceModel? = nil) -> URL? {
        if let sessionAttachmentsRootOverride {
            return sessionAttachmentsRootOverride()?.standardizedFileURL
        }
        return AgentSessionStorageInputs.retainedAttachmentsRoot(
            workspace: workspace ?? workspaceManager?.activeWorkspace,
            isSuppressed: attachmentPersistenceIsSuppressed()
        )
    }

    /// Low-priority, once-per-process sweep of a workspace's attachment storage: session folders
    /// whose transcript is gone, and temporary copies older than seven days not pending anywhere.
    /// Called from the live workspace-switch path once the activation owns the session index.
    func scheduleSessionAttachmentSweepIfNeeded(for workspace: WorkspaceModel?) {
        guard clearConsumedAttachmentsAfterProviderConsumption,
              let root = sessionAttachmentsRootURL(for: workspace),
              Self.sweptSessionAttachmentRoots.insert(root.path).inserted
        else { return }
        let agentSessionsFolder = root.deletingLastPathComponent()
        let temporaryRoot = attachmentWorkspaceDirectoryURL().map { AgentAttachmentStore.managedStorageRootURL(for: $0) }
        let delayNanoseconds = sessionAttachmentSweepDelayNanoseconds
        sessionAttachmentSweepTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self else { return nil }
            let protection = await runtimeHost.w25AttachmentSweepProtection()
            return await Task.detached(priority: .background) {
                AgentSessionAttachmentStore.sweep(
                    agentSessionsFolder: agentSessionsFolder,
                    temporaryRoot: temporaryRoot,
                    protectedSessionIDs: protection.sessionIDs,
                    protectedTemporaryPaths: protection.temporaryPaths
                )
            }.value
        }
    }

    /// Local image files this tab's Agent session attached itself — the in-flight turn plus any
    /// earlier user turns whose copies still exist — restricted to the app-managed attachment
    /// store. Used as exact-file Oracle image authority; returns nothing unless the tab is still
    /// bound to `agentSessionID`, so another session's attachments are never authorized.
    func oracleAuthorizedAttachmentPaths(tabID: UUID, agentSessionID: UUID?) async -> [String] {
        let location = attachmentWorkspaceDirectoryURL().map {
            AgentSessionAttachmentLocation(workspaceDirectory: $0, retainedRoot: sessionAttachmentsRootURL())
        }
        return await runtimeHost.w25OracleAuthorizedAttachmentPaths(
            tabID: tabID, agentSessionID: agentSessionID,
            location: location
        )
    }

    @AgentSessionActor
    static func oracleAuthorizedAttachmentPaths(session: AgentTabSession, agentSessionID: UUID, location: AgentSessionAttachmentLocation) -> [String] {
        AgentSessionRuntimeHost.w25OracleAuthorizedAttachmentPaths(session: session, agentSessionID: agentSessionID, location: location)
    }
}

struct AgentAttachmentFailure: Equatable {
    let fileName: String
    let reason: String
}

struct AgentAttachmentIntakeOutcome {
    var imported: [AgentFileAttachment]
    var failures: [AgentAttachmentFailure]
}
