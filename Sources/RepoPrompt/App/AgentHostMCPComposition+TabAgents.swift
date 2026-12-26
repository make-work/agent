import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptWorkspaceCore

extension MCPBoundTab {
    typealias AgentReplies = AgentManageMCPToolService

    /// `agent_manage` for an outside app. Saved chats are read off the main thread, which is only
    /// needed for chats that are open.
    func executeAgentManage(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let op = AgentMCPToolHelpers.normalizedString(args["op"])?.lowercased() ?? "list_sessions"
        switch op {
        case "list_agents":
            return try await listAgents(args, resources: resources)
        case "list_workflows":
            let disabledTools = await ToolAvailability.disabledTools()
            return await AgentReplies.listWorkflows(
                AgentWorkflowStore.shared.allWorkflows, disabledToolNames: disabledTools
            )
        case "list_sessions":
            return try await listChats(args, resources: resources)
        case "get_log":
            let (id, reference) = try await Self.chatReference(args)
            return try await AgentReplies.logReply(chat(id, reference: reference, resources: resources), args: args)
        case "extract_handoff", "handoff":
            let (id, reference) = try await Self.chatReference(args)
            let request = try AgentReplies.HandoffRequest(args)
            return try await AgentReplies.handoffReply(chat(id, reference: reference, resources: resources), request) { tabID in
                try await selectedFiles(of: id, in: tabID, resources: resources)
            }
        case "create_session":
            return try await AgentRunHostAdmission(tab: self, resources: resources).createChat(args)
        case "resume_session":
            return try await AgentRunHostAdmission(tab: self, resources: resources).resumeChat(args)
        case "stop_session":
            return try await stopChat(args, resources: resources)
        case "cleanup_sessions":
            return try await deleteChats(args, resources: resources)
        case "cleanup_subagents":
            _ = try await AgentReplies.cleanupSubagentsRequest(args)
            throw AgentReplies.needsAgentSession
        case "list_pinned_sessions", "set_session_pin", "reorder_pinned_sessions":
            return try await managePins(op, args: args, resources: resources)
        default:
            throw AgentReplies.unsupported(op)
        }
    }

    @MainActor
    static func chatReference(_ args: [String: Value]) throws -> (id: UUID, reference: String) {
        let reference = try AgentMCPToolHelpers.requireNonEmptyString(args["session_id"], name: "session_id")
        guard let id = UUID(uuidString: reference.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        return (id, reference)
    }

    // MARK: Lists

    @MainActor
    private func listAgents(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let rolesOnly = try AgentReplies.parseBool(args["roles_only"], name: "roles_only", defaultValue: false)
        let workspace = try await content(resources).workspace()
        let availability = try await resources.providers().agents.settings.agentModeAvailabilityContext
        return try await AgentReplies.listAgents(
            availability: availability, workspaceID: workspace.id, openCodeWorkspacePath: workspace.repoPaths.first,
            rolesOnly: rolesOnly,
            restrictedDiscovery: resources.settings.effectiveAgentModelsProfile(workspaceID: workspace.id).restrictMCPAgentDiscoveryToRoleLabels
        )
    }

    private func listChats(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let limit = max(1, args["limit"]?.intValue ?? 100)
        let workspace = try await content(resources).workspace()
        let saved = try await AgentSessionDataService.shared.listAgentSessionsMeta(for: workspace)
        try await requireCurrent()
        // The user renames a chat by its tab.
        let names = Dictionary(workspace.composeTabs.compactMap { tab in
            tab.activeAgentSessionID.map { ($0, AgentSessionRestoreSupport.normalizedSessionTitle(tab.name)) }
        }, uniquingKeysWith: { first, _ in first })
        var rows: [UUID: [String: Value]] = [:]
        for meta in saved {
            var row = AgentReplies.summary(meta)
            if let name = names[meta.id] { row["name"] = .string(name) }
            rows[meta.id] = row
        }
        let parents = Dictionary(saved.compactMap { meta in meta.parentSessionID.map { (meta.id, $0) } }, uniquingKeysWith: { first, _ in first })
        await rows.merge(AgentRunHostAdmission.openTabChats(workspaceID: workspaceID, parents: parents)) { _, open in open }
        let matching = AgentReplies.matching(Array(rows.values), args: args)
        return await AgentInspectionPresence.project(.object(["sessions": .array(matching.prefix(limit).map(Value.object))]))
    }

    // MARK: Transcripts

    private func chat(_ id: UUID, reference: String, resources: MCPTabClientResources) async throws -> AgentReplies.HandoffSessionInfo {
        if let open = try await AgentRunHostAdmission.openTabChat(id, workspaceID: workspaceID) { return open }
        let workspace = try await content(resources).workspace()
        guard let saved = try await AgentSessionDataService.shared.readSavedConversationProjection(id: id, for: workspace) else {
            throw AgentReplies.notFound(reference)
        }
        try await requireCurrent()
        // It may have been opened, and continued, while its file was read.
        if let open = try await AgentRunHostAdmission.openTabChat(id, workspaceID: workspaceID) { return open }
        return AgentReplies.savedChat(saved, tabName: workspace.composeTabs.first { $0.id == saved.composeTabID }?.name) {
            AgentModelCatalog.displayName(for: $0, agentKind: $1)
        }
    }

    private func selectedFiles(of id: UUID, in tabID: UUID, resources: MCPTabClientResources) async throws -> String {
        let targetContext = DomainContextIdentity(workspaceID: workspaceID, contextID: tabID)
        let tab = MCPTabContent(context: targetContext, store: resources.store, namedWindow: nil)
        let source = try await resources.lookupSource(of: tab)
        guard source.activeAgentSessionID == id else { throw MCPFileToolAuthorityFailure.superseded }
        let basis = try await tab.basis(source, resources: resources)
        let reading = try await tab.read(flushingSelection: source.worktreeBindings.isEmpty)
        let selection = reading.selection
        let lease = try await resources.lease(targetContext)
        let contents = try await AgentProviderContextBuilder.forkFileContentsBlock(
            selection: selection, tokenCap: 60000, store: lease.resources.files, lookupContext: lease.lookupContext(for: source)
        )
        try await requireCurrent()
        try await tab.validate(basis, reading: reading)
        return contents
    }

    // MARK: Stopping

    private func stopChat(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let (id, reference) = try await Self.chatReference(args)
        try await requireCurrent()
        if let stopped = try await AgentRunHostAdmission.stopOpenTabChat(id, workspaceID: workspaceID) { return stopped }
        let workspace = try await content(resources).workspace()
        guard try await AgentSessionDataService.shared.metadataRecordForSessionID(id, for: workspace) != nil else {
            throw AgentReplies.notFound(reference)
        }
        throw AgentReplies.notLive(reference)
    }

    // MARK: Deleting

    private typealias Refusal = AgentReplies.CleanupAuthorityFailure

    struct ChatToDelete {
        let name: String
        let isMCPOriginated: Bool
        let isBusy: Bool
        /// Whoever controls an open chat, by `agent_run` or by having created it.
        var control: AgentRunSessionStore.Registration?
    }

    /// Deletes finished chats that an app made. One that can't be deleted doesn't stop the others.
    private func deleteChats(_ args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let ids = try await AgentReplies.cleanupSessionIDs(args)
        try await requireCurrent()
        var deleted: [[String: Value]] = [], skipped: [[String: Value]] = [], remaining = ids[...]
        while let id = remaining.first, !Task.isCancelled {
            remaining = remaining.dropFirst()
            let (isDeleted, row) = await deleteChat(id, resources: resources)
            if isDeleted { deleted.append(row) } else { skipped.append(row) }
        }
        return AgentManageCleanupDiagnostics.response(
            deletedSessions: deleted, skippedSessions: skipped, unprocessedSessions: remaining.map {
                ["session_id": .string($0.uuidString), "reason": .string("cancelled_before_processing")]
            }, requestedIDs: ids, wasCancelled: Task.isCancelled
        )
    }

    private func deleteChat(_ id: UUID, resources: MCPTabClientResources) async -> (isDeleted: Bool, row: [String: Value]) {
        var name = "Unknown"
        var attempt: AgentSessionDeletionRegistry.AttemptToken?
        func row(_ details: [String: Value]) -> [String: Value] {
            details.merging(["session_id": .string(id.uuidString), "name": .string(name)]) { detail, _ in detail }
        }
        let refusal: [String: Value]
        do {
            guard await isCurrent() else { throw Refusal(subreason: "caller_or_workspace_changed") }
            let workspace = try await content(resources).workspace()
            guard let chat = try await chatToDelete(id, in: workspace) else { throw Refusal(subreason: "already_absent") }
            name = chat.name
            guard chat.isMCPOriginated else { throw Refusal(subreason: "not_mcp_originated") }
            guard !chat.isBusy else { throw Refusal(subreason: "skipped_active") }
            if let control = chat.control {
                // An idle chat created on a retained saved host still holds its control registration,
                // which would block host drain unless released before retiring the host.
                let idleRetainedControl = try await AgentRunHostAdmission.releaseIdleRetainedControl(
                    id, workspaceID: workspace.id, control: control
                )
                if let idleRetainedControl {
                    await AgentRunSessionStore.cleanup(registration: idleRetainedControl)
                }
            }
            // A chat that is open without a window is saved and closed first, unless it is busy.
            guard await WindowStatesManager.shared.releasePreparedOversightOwnerForVisit(sessionID: id) else {
                throw Refusal(subreason: "skipped_active")
            }
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: id, for: workspace)
            let token = try await AgentReplies.beginCleanup(id, in: workspace, saved: saved, origin: .mcpClient())
            attempt = token
            let open = try await AgentSessionDataService.destructiveCommitFence.withValue({ await isCurrent() }) {
                try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.mcpClient()) {
                    try await deleteIfIdle(id, control: chat.control, in: workspace)
                }
            }
            // The chat is gone for good, so finish even if the client gives up now.
            let (isSettled, cleanup) = await Task {
                await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(token)
                let isSettled = await forget(id, in: workspace, deletedBy: open?.window, resources: resources)
                if open != nil { return (isSettled, open?.cleanup) }
                guard let handle = saved?.resolvedProviderCleanupHandle else { return (isSettled, nil) }
                return await (isSettled, ProviderConversationCleanupRegistry().cleanup(
                    handle, action: resources.settings.providerConversationCleanupAction()
                ))
            }.value
            var details: [String: Value] = ["durable": .bool(true)]
            if let cleanup {
                var reply: [String: Value] = ["status": .string(cleanup.status)]
                reply["message"] = cleanup.message.map(Value.string)
                details["provider_cleanup"] = .object(reply)
            }
            if !isSettled {
                details["reason"] = .string("local_cleanup_failed")
                details["message"] = .string("A tab still refers to the deleted chat.")
            }
            return (true, row(details))
        } catch let error as Refusal {
            refusal = row(["reason": .string(error.subreason)])
        } catch is AgentSessionDestructiveCommitRefused where attempt != nil {
            refusal = AgentManageCleanupDiagnostics.commitRefusedItem(sessionID: id, name: name)
        } catch is CancellationError {
            refusal = row(["reason": .string("cancelled_before_mutation")])
        } catch {
            let reason = error is AgentSessionDeletionRegistry.AdmissionError ? "scope_persistence_unavailable"
                : attempt == nil ? "resolution_failed" : "delete_failed"
            refusal = row(["reason": .string(reason), "message": .string(error.localizedDescription), "durable": .bool(false)])
        }
        if let attempt { await AgentSessionDurableDeletionReporter.didFailDurableDeletion(attempt) }
        return (false, refusal)
    }

    private func chatToDelete(_ id: UUID, in workspace: WorkspaceModel) async throws -> ChatToDelete? {
        if let open = try await AgentRunHostAdmission.openTabChatToDelete(id, workspaceID: workspace.id) {
            return open
        }
        guard let meta = try await AgentSessionDataService.shared.metadataRecordForSessionID(id, for: workspace)?.agentSessionMeta() else {
            return nil
        }
        let wasRunning = meta.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))?.isActive == true
        let isRunning = await AgentReplies.cleanupRunIsActive(sessionID: id)
        return .init(name: meta.name, isMCPOriginated: meta.isMCPOriginated, isBusy: wasRunning || isRunning)
    }

    /// Checks again that the chat is idle, with no wait before the deletion starts. Returns the
    /// window that had it open.
    @MainActor
    private func deleteIfIdle(
        _ id: UUID, control: AgentRunSessionStore.Registration?, in workspace: WorkspaceModel
    ) async throws -> (window: WindowState, cleanup: ProviderConversationCleanupOutcome?)? {
        let writerScopeID = try await AgentRunHostAdmission.prepareTabCleanupWriterScopeID(
            id, workspaceID: workspace.id, control: control
        )
        for window in windows(holding: workspace.id) where window.workspaceManager.activeWorkspaceID == workspace.id {
            let agents = window.agentModeViewModel
            guard writerScopeID == nil || writerScopeID == agents.runtimeSessionStore.id,
                  let tabID = window.workspaceManager.workspace(withID: workspace.id)?.composeTabs.first(where: { $0.activeAgentSessionID == id })?.id,
                  agents.boundSessionID(for: tabID) == id else { continue }
            let ownTabID = self.tabID
            return try await (window, agents.deleteSession(tabID: tabID, workspace: workspace) { Self.closesWithItsChat($0, ownTabID: ownTabID) })
        }
        guard writerScopeID == nil else { throw Refusal(subreason: "target_state_unresolved") }
        try await AgentSessionDataService.shared.deleteAgentSession(id: id, for: workspace)
        return nil
    }

    @MainActor
    private func windows(holding workspaceID: UUID) -> [WindowState] {
        WindowStatesManager.shared.allWindows.filter { !$0.isClosing && $0.workspaceManager.workspace(withID: workspaceID) != nil }
    }

    /// Clears what still refers to a deleted chat. An open window does that in its own copy of the
    /// workspace. True when no tab refers to the chat any more.
    @MainActor
    private func forget(
        _ id: UUID, in workspace: WorkspaceModel, deletedBy owner: WindowState?, resources: MCPTabClientResources
    ) async -> Bool {
        let windows = windows(holding: workspace.id)
        for window in windows where window !== owner {
            await window.agentModeViewModel.finalizeDeletedAgentSessionReferences(
                sessionID: id, workspaceID: workspace.id, reason: "agent_manage.cleanup_sessions"
            )
        }
        if let registration = await AgentRunSessionStore.currentRegistration(for: id) {
            await AgentRunSessionStore.cleanup(registration: registration)
        }
        let tabs = workspace.composeTabs + workspace.stashedTabs.map(\.tab)
        guard windows.isEmpty, owner == nil, let tabID = tabs.first(where: { $0.activeAgentSessionID == id })?.id else { return true }
        guard let fileURL = await resources.store.canonicalWorkspaceSnapshot(workspace.id)?.document.fileURL else { return false }
        let ownTabID = self.tabID
        return await WorkspaceManagerViewModel.settleDeletedAgentSessionReferencesInCanonicalWorkspace(
            [id], expectedTabIDs: [id: tabID], workspaceID: workspace.id, fileURL: fileURL, connectionID: connectionID,
            authority: DomainWorkspaceAuthorityClient(store: resources.store, windowID: route.identity.routeID)
        ) { Self.closesWithItsChat($0, ownTabID: ownTabID) }.isEmpty
    }

    /// The client's own tab stays, and so does one that still holds something else.
    private static func closesWithItsChat(_ tab: ComposeTabState, ownTabID: UUID?) -> Bool {
        tab.id != ownTabID && tab.promptText.isEmpty && tab.selection.isEmptyForSelectedFileTree && tab.activeChatSessionID == nil
    }

    // MARK: Pins

    private func managePins(_ op: String, args: [String: Value], resources: MCPTabClientResources) async throws -> Value {
        let content = content(resources), workspaceID = workspaceID
        let basis = try await content.basis(lookupSource, resources: resources)
        switch op {
        case "set_session_pin":
            let (id, reference) = try await Self.chatReference(args)
            return try await content.changePins(from: self, basis: basis) { sidebar in
                guard let row = sidebar.rows(sidebar.tabs).first(where: { $0.sessionID == id }),
                      let tab = sidebar.tabs.first(where: { $0.id == row.tabID })
                else { throw AgentSessionTargetOperationGuard.denialError(reference: reference) }
                guard let requested = args["pinned"] else { throw MCPError.invalidParams("pinned is required.") }
                let pinned = try AgentReplies.parseBool(requested, name: "pinned", defaultValue: false)
                let changes: [UUID: MCPTabContent.Pin] = tab.isPinned == pinned ? [:] : [tab.id: .init(isPinned: pinned, order: pinned ? tab.pinnedOrder : nil)]
                return (.object([
                    "session_id": .string(id.uuidString), "pinned": .bool(pinned), "changed": .bool(!changes.isEmpty)
                ]), changes)
            }
        case "reorder_pinned_sessions":
            let request = try AgentReplies.PinOrderRequest(args)
            return try await content.changePins(from: self, basis: basis) { sidebar in
                let ordered = try request.tabs(in: sidebar.tabs) { AgentReplies.pinnedChats(sidebar.rows($0)) }
                let current = Dictionary(sidebar.tabs.map { ($0.id, $0.pinnedOrder) }, uniquingKeysWith: { first, _ in first })
                var changes: [UUID: MCPTabContent.Pin] = [:]
                for (order, tabID) in ordered.enumerated() where (current[tabID] ?? nil) != order {
                    changes[tabID] = .init(isPinned: true, order: order)
                }
                return (request.reply(workspaceID), changes)
            }
        default:
            return try await content.changePins(from: self, basis: basis) { sidebar in
                (AgentReplies.pinnedReply(AgentReplies.pinnedChats(sidebar.rows(sidebar.tabs)), in: workspaceID, tabs: sidebar.tabs), [:])
            }
        }
    }
}

extension MCPTabContent {
    struct Pin {
        let isPinned: Bool
        let order: Int?
    }

    /// The workspace's tabs, and the rows the sidebar shows for a list of tabs.
    @MainActor
    struct Sidebar {
        let tabs: [ComposeTabState]
        let rows: ([ComposeTabState]) -> [AgentModeViewModel.SidebarSession]
    }

    private struct TabsMoved: Error {}

    /// Lets `decide` answer from the newest sidebar, and applies the pins it returns.
    func changePins(
        from origin: MCPBoundTab, basis: Basis, _ decide: @escaping @MainActor @Sendable (Sidebar) throws -> (reply: Value, pins: [UUID: Pin])
    ) async throws -> Value {
        for _ in 0 ..< 4 {
            try await origin.requireCurrent()
            let workspace = try await workspace()
            let records = try await AgentSessionDataService.shared.metadataRecords(for: workspace)
            let shown: Value? = try await inEditor { window in
                try await changePins(in: window, from: origin, basis: basis, records: records, decide)
            }
            if let shown {
                try await validate(basis)
                return shown
            }
            let tabs = workspace.composeTabs
            let (reply, pins) = try await MainActor.run { try decide(Self.savedSidebar(tabs, records: records)) }
            try await validate(basis)
            guard !pins.isEmpty else { return reply }
            do {
                _ = try await commitToRecord(from: origin, basis: basis, onlyIf: { !hasEditor }) { workspace, _ in
                    guard workspace.composeTabs == tabs else { throw TabsMoved() }
                    for index in workspace.composeTabs.indices {
                        guard let pin = pins[workspace.composeTabs[index].id] else { continue }
                        workspace.composeTabs[index].isPinned = pin.isPinned
                        workspace.composeTabs[index].pinnedOrder = pin.order
                    }
                }
                return reply
            } catch is TabsMoved {}
        }
        throw AgentHostWorkspaceResources.Failure.contextChanged
    }

    @MainActor
    private func changePins(
        in window: WindowState, from origin: MCPBoundTab, basis: Basis, records: [AgentSessionMetadataRecord],
        _ decide: @MainActor (Sidebar) throws -> (reply: Value, pins: [UUID: Pin])
    ) async throws -> Value? {
        let manager = window.workspaceManager
        guard origin.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
        guard let workspace = manager.workspace(withID: workspaceID) else { return nil }
        let isActive = manager.activeWorkspaceID == workspace.id
        let (reply, pins) = try decide(
            isActive
                ? Sidebar(tabs: workspace.composeTabs, rows: { window.agentModeViewModel.sidebarSessions(for: $0) })
                : Self.savedSidebar(workspace.composeTabs, records: records)
        )
        guard !pins.isEmpty else { return reply }
        try check(basis, in: workspace)
        let changed = manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: Set(pins.keys)) { id, tab in
            guard let pin = pins[id] else { return }
            tab.isPinned = pin.isPinned
            tab.pinnedOrder = pin.order
        }
        if isActive, let current = manager.activeWorkspace { window.promptManager.refreshComposeTabsFromWorkspace(current) }
        manager.markWorkspaceDirty(workspaceID: workspace.id)
        _ = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspace.id)
        guard changed.count == pins.count else { throw AgentHostWorkspaceResources.Failure.contextChanged }
        return reply
    }

    @MainActor
    private static func savedSidebar(_ tabs: [ComposeTabState], records: [AgentSessionMetadataRecord]) -> Sidebar {
        let tabIDs = Dictionary(tabs.compactMap { tab in tab.activeAgentSessionID.map { ($0, tab.id) } }, uniquingKeysWith: { first, _ in first })
        let index = Dictionary(records.compactMap { record in
            tabIDs[record.id].flatMap { record.sidebarEntry(tabID: $0) }.map { (record.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return .init(tabs: tabs) { tabs in
            AgentModeSidebarSessionBuilder(
                allTabs: tabs, rowTabs: tabs.filter { $0.activeAgentSessionID != nil }, sessionSnapshots: [:],
                authoritativeSessionIDByTabID: Dictionary(
                    tabs.compactMap { tab in tab.activeAgentSessionID.map { (tab.id, $0) } }, uniquingKeysWith: { first, _ in first }
                ),
                sessionIndex: index, sessionListSortDates: [:], restoreBaseline: nil, mcpControlledTabIDs: []
            ).build()
        }
    }
}

// MARK: New and reopened chats

extension AgentRunHostAdmission {
    static func admittedInteractiveWriterIdentity(
        workspaceID: UUID,
        sessionID: UUID?
    ) async -> AgentSessionRuntimeStore.WriterIdentity? {
        guard let sessionID,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope.installedInteractions != nil,
              let command = try? writer.admitCommand().get()
        else { return nil }
        return command.identity
    }

    static func currentInteractiveCommand(
        for identity: AgentSessionRuntimeStore.WriterIdentity?
    ) async -> AgentSessionRuntimeStore.Command? {
        guard let identity,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                  workspaceID: identity.workspaceID, sessionID: identity.sessionID
              ),
              writer.identity == identity,
              writer.scope.installedInteractions != nil
        else { return nil }
        return try? writer.admitCommand().get()
    }

    static func openTabChats(workspaceID: UUID, parents: [UUID: UUID]) async -> [UUID: [String: Value]] {
        let store = AgentSessionRuntimeStore.shared
        var rows: [UUID: [String: Value]] = [:]
        for session in store.censusSessions(workspaceID: workspaceID) {
            guard let id = session.activeAgentSessionID,
                  case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: id) else { continue }
            rows[id] = AgentManageMCPToolService.summary(writer, savedParentID: parents[id])
        }
        return rows
    }

    private static func openTabWriter(_ id: UUID, workspaceID: UUID) throws -> AgentSessionRuntimeStore.Writer? {
        switch AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: workspaceID, sessionID: id) {
        case let .unique(writer): writer.session.hasLoadedPersistedState ? writer : nil
        case .unavailable(.absent): nil
        case .conflicting, .unavailable: throw MCPError.invalidParams("The session is not available right now. Retry the request.")
        }
    }

    static func openTabChat(_ id: UUID, workspaceID: UUID) async throws -> AgentManageMCPToolService.HandoffSessionInfo? {
        guard let writer = try openTabWriter(id, workspaceID: workspaceID) else { return nil }
        let session = writer.session
        guard session.permitsBoundOperationAndSave else {
            throw MCPError.invalidParams(session.restorationAdmissionFailureMessage ?? "The session transcript is unavailable.")
        }
        writer.scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        let name = AgentMCPCanonicalSessionResolver.displayName(for: writer)
        return .init(
            sessionID: id, parentSessionID: session.parentSessionID, name: name, transcript: session.transcript,
            sourceTabID: session.tabID, sourceTabName: name, sourceAgentName: session.selectedAgent.displayName,
            sourceModelName: AgentModelCatalog.displayName(for: session.selectedModelRaw, agentKind: session.selectedAgent),
            isLive: true
        )
    }

    static func stopOpenTabChat(_ id: UUID, workspaceID: UUID) async throws -> Value? {
        guard let writer = try openTabWriter(id, workspaceID: workspaceID),
              let command = try? writer.admitCommand().get(),
              let session = writer.scope.mcp.settledSession(for: command.writer) else { return nil }
        return await AgentManageMCPToolService.stop(writer, session: session)
    }

    private static func isTabCleanupBusy(_ writer: AgentSessionRuntimeStore.Writer) -> Bool {
        AgentManageMCPToolService.hasUnfinishedWork(writer)
            || writer.scope.mcp.mcpSnapshot(for: writer.session)?.status.isTerminal == false
    }

    static func releaseIdleRetainedControl(
        _ id: UUID,
        workspaceID: UUID,
        control: AgentRunSessionStore.Registration
    ) async throws -> AgentRunSessionStore.Registration? {
        guard let writer = try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID),
              writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == id
        else { return nil }
        guard !isTabCleanupBusy(writer) else {
            throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "skipped_active")
        }
        guard writer.session.mcpControlContext?.registration == control else { return nil }
        writer.session.mcpControlContext = nil
        return control
    }

    static func openTabChatToDelete(_ id: UUID, workspaceID: UUID) async throws -> MCPBoundTab.ChatToDelete? {
        guard let writer = try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID) else { return nil }
        return .init(
            name: AgentMCPCanonicalSessionResolver.displayName(for: writer),
            isMCPOriginated: writer.session.isMCPOriginated,
            isBusy: isTabCleanupBusy(writer),
            control: writer.session.mcpControlContext?.registration
        )
    }

    static func prepareTabCleanupWriterScopeID(
        _ id: UUID,
        workspaceID: UUID,
        control: AgentRunSessionStore.Registration?
    ) async throws -> UUID? {
        if try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID) == nil {
            // A chat that never ran would count as running for as long as its last controller is known.
            if let control { await AgentRunSessionStore.cleanup(registration: control) }
            guard await !AgentManageMCPToolService.cleanupRunIsActive(sessionID: id) else {
                throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "skipped_active")
            }
        }
        let writer = try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID)
        if let writer, isTabCleanupBusy(writer) {
            throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "skipped_active")
        }
        return writer?.scope.id
    }

    /// Adds a chat that waits for its first message.
    func createChat(_ args: [String: Value]) async throws -> Value {
        let workspace = try await writableWorkspace()
        // Check the model first, so a wrong one leaves no empty chat behind.
        let availability = try await W25AppHostMainActorBridge.agentModeAvailabilityContext(
            settings: providerEnvironment().settings
        )
        let selection = try await AgentMCPSelectionResolver.resolve(
            modelID: AgentMCPToolHelpers.normalizedString(args["model_id"]), defaultTaskLabel: .engineer,
            availability: availability, workspaceID: workspaceID
        )
        let model = AgentManageMCPToolService.resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        let creation = try await AgentHostSessionCreation.publish(
            from: self, name: AgentMCPToolHelpers.normalizedString(args["session_name"])
        )
        let writer = creation.command.writer
        do {
            func requireOwner() throws {
                try creation.requireProvisionalPlacement()
                guard sourceIsCurrent else { throw MCPFileToolAuthorityFailure.superseded }
            }
            let parameters = try await selection.resolveParameters(
                args["model_parameters"], workspacePath: StandardizedPath.canonicalWorkspaceRootPaths(workspace.repoPaths).first
            )
            _ = try await takeControl(
                of: creation.command, on: creation.host, role: selection.taskLabelKind, isNew: true, requiresIdle: true, requireOwner: requireOwner
            )
            try await configure(writer.session, on: creation.host, model: model, parameters: parameters, requireOwner: requireOwner)
            let committed = try await creation.commitConfiguredCreation()
            let coordinator = await AgentSessionLinksHostCoordinator.resolveSharedCoordinator()
            coordinator.retainChildControl(committed, host: creation.host)
        } catch {
            await creation.discardIfProvisional()
            throw error
        }
        await followChat(of: writer)
        return .object(AgentManageMCPToolService.summary(writer))
    }

    /// Opens a saved chat, or takes over an open one, without starting a run.
    func resumeChat(_ args: [String: Value]) async throws -> Value {
        let (id, reference) = try await MCPBoundTab.chatReference(args)
        _ = try await canonicalSnapshot()
        try requireSpawnSource()
        let availability = try await W25AppHostMainActorBridge.agentModeAvailabilityContext(
            settings: providerEnvironment().settings
        )
        let selection = try await AgentMCPSelectionResolver.resolve(
            modelID: AgentMCPToolHelpers.normalizedString(args["model_id"]),
            availability: availability, workspaceID: workspaceID
        )
        let model = AgentManageMCPToolService.resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        let changesModel = AgentMCPToolHelpers.normalizedString(args["model_id"]) != nil
            || AgentMCPToolHelpers.normalizedString(args["reasoning_effort"]) != nil || args["model_parameters"] != nil

        let coordinator = await AgentSessionLinksHostCoordinator.resolveSharedCoordinator()
        coordinator.beginPreparedOversightPreparation(id)
        defer { coordinator.endPreparedOversightPreparation(id) }
        let writer: AgentSessionRuntimeStore.Writer
        do {
            writer = try await loadedWriter(id)
        } catch AgentSavedSessionTargetLoader.Failure.missing {
            throw AgentManageMCPToolService.notFound(reference)
        }
        let command = try writer.admitCommand().get()
        let session = writer.session
        guard let host = writer.scope.executableHost, let activation = host.workspaceActivation,
              let executor = writer.scope.linkExecution,
              let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID), endpoint.sessionID == id
        else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }

        // Taking over a chat ends its oversight of other chats, so one that has any is refused.
        let isUsersOwn = AgentSessionMCPRuntime.isMCPResidentAppOwned(session)
        let hasLinks = isUsersOwn ? await executor.agentSessionLinkHasActiveOutboundLink(endpoint) : false
        func requireOwner() throws {
            try command.requireCurrent()
            guard sourceIsCurrent, activation.owns(scope: writer.scope, route: host.route) else { throw MCPFileToolAuthorityFailure.superseded }
            if isUsersOwn { try executor.mcpRequireResidentLinkFence(endpoint, authoritativeHasLinks: hasLinks) }
            guard !changesModel || !session.runState.isActive else {
                throw MCPError.invalidParams(
                    "Cannot change model settings while this session is actively running. Retry resume_session after the current run completes."
                )
            }
        }
        try requireOwner()
        let parameters = try await AgentMCPModelParameterSupport.merged(
            inherited: selection.modelParameterSelections,
            explicit: AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: AgentProviderKind(rawValue: model.agent ?? session.selectedAgent.rawValue),
                modelRaw: model.model ?? session.selectedModelRaw,
                workspacePath: AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
                    bindings: session.worktreeBindings,
                    fallbackWorkspacePath: StandardizedPath.canonicalWorkspaceRootPaths(canonicalWorkspace().repoPaths).first
                )
            )
        )
        // Someone who already controls the chat goes on doing so. Their waits must not end.
        let control = try await session.mcpControlContext?.sessionID == id ? nil : takeControl(
            of: command, on: host, role: selection.taskLabelKind, isNew: false, requiresIdle: changesModel, requireOwner: requireOwner
        )
        do {
            if changesModel {
                try await configure(session, on: host, model: model, parameters: parameters, requireOwner: requireOwner)
                session.isDirty = true
            }
            if session.isDirty, case let .failure(failure) = await writer.scope.persistence.flushSaveRequired(writer: writer) {
                throw MCPError.internalError(failure.message)
            }
            try requireOwner()
        } catch {
            if let control, session.mcpControlContext == control, !session.runState.isActive, let interactions = writer.scope.installedInteractions {
                _ = await writer.scope.mcp.deactivateControlContext(
                    session: session, expectedContext: control, approvalStore: interactions.approvalStore, cleanupRegistration: true
                )
            }
            throw error
        }
        coordinator.retainChildControl(command, host: host)
        await followChat(of: writer)
        return .object(AgentManageMCPToolService.summary(writer))
    }

    /// Only a new chat is marked as made by an app, because apps may delete those.
    private func takeControl(
        of command: AgentSessionRuntimeStore.Command, on host: AgentSessionRuntimeHost, role: AgentModelCatalog.TaskLabelKind?,
        isNew: Bool, requiresIdle: Bool, requireOwner: @escaping () throws -> Void
    ) async throws -> AgentMCPControlContext {
        let session = command.writer.session
        guard let interactions = host.scope.installedInteractions else { throw MCPFileToolAuthorityFailure.unavailable }
        return try await host.scope.mcp.activateControlContext(
            command: command, activationID: UUID(), originatingConnectionID: connectionID, taskLabelKind: role,
            startPending: false, markSessionAsMCPOriginated: isNew, requireInactiveRunState: requiresIdle, resources: .init(
                approvalStore: interactions.approvalStore, approvalScope: interactions.approvalScope(for: session),
                providerBindings: host.providerBindingService, perfRecorder: session.perfRecorder
            ), revalidateAdmission: { _ in try requireOwner() }
        )
    }

    private func configure(
        _ session: AgentTabSession, on host: AgentSessionRuntimeHost, model: (agent: String?, model: String?, effort: String?),
        parameters: [ACPModelParameterSelection], requireOwner: () throws -> Void
    ) async throws {
        guard let availability = host.workspaceActivation?.modelAvailability else { throw MCPFileToolAuthorityFailure.unavailable }
        let selection = AgentModelCatalog.normalizeSelection(
            agentRaw: model.agent ?? session.selectedAgent.rawValue, modelRaw: model.model ?? session.selectedModelRaw,
            availability: availability, preserveUnavailableAgent: true
        )
        try await host.configureMCPModel(
            for: session, selection: selection, reasoningEffortRaw: model.effort, parameters: parameters, requireAdmission: requireOwner
        )
    }

    /// The client's next calls work in the chat's tab. An archived chat has none to work in.
    private func followChat(of writer: AgentSessionRuntimeStore.Writer) async {
        guard case let .tab(client, _) = origin, let workspace = try? await canonicalWorkspace(),
              let tab = workspace.composeTabs.first(where: {
                  $0.id == writer.session.tabID && $0.activeAgentSessionID == writer.identity.sessionID
              })
        else { return }
        await client.follow(client.route.tabSnapshot(
            tab, workspaceID: workspace.id, checkout: .hydrated(writer.session.worktreeBindings)
        ))
    }
}
