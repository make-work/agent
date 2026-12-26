import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    func makeHostFileReadResources(_ lease: AgentHostWorkspaceResources.Lease) async -> MCPFileReadResources {
        let route = self.route
        let settings = modelRouterSettingsStore
        let hostObjectID = ObjectIdentifier(self)
        let savedCarrierTab: ComposeTabState? = if let activation = workspaceActivation,
                                                   let savedSessionID = activation.savedCarrierSessionID,
                                                   let workspaceID = activation.key.owner.workspaceID,
                                                   let session = scope.sessions.values.first(where: { $0.activeAgentSessionID == savedSessionID })
        {
            activation.executionTab(
                in: lease.snapshot, workspaceID: workspaceID, tabID: session.tabID, sessionID: savedSessionID
            )
        } else {
            nil
        }
        return await MainActor.run {
            MCPFileReadResources(workspace: lease, settings: settings, contentEffects: .init(
                artifact: { [weak self] requested, translated, start, count, _, lookup, worktreeScope in
                    guard let self else { throw MCPFileToolAuthorityFailure.superseded }
                    return try await readHostSelectedGitArtifact(requested: requested, translated: translated, start: start, count: count, lookup: lookup, worktreeScope: worktreeScope)
                },
                selectRead: { [weak self] connection, snapshot, validateResources, lookup, reply, path, physical in
                    guard let self, let intent = AutoSliceSelection.readFileSelection(from: reply, fallbackPath: path) else { return nil }
                    let ranges: [LineRange]? = if case let .slice(entry) = intent { entry.ranges } else { nil }
                    return try await applyHostReadSelection(connection, snapshot: snapshot, validateResources: validateResources, lookup: lookup, files: [physical], slices: ranges.map { [physical: $0] } ?? [:])
                }, selectSearch: { [weak self] connection, snapshot, validateResources, lookup, mode, lines, reply, paths in
                    guard let self, !paths.isEmpty else { return nil }
                    var slices: [String: [LineRange]] = [:]
                    if AutoSliceSelection.shouldSliceFileSearch(mode: mode, contextLines: lines) {
                        let ranges = Dictionary(uniqueKeysWithValues: AutoSliceSelection.searchEntries(from: reply.contentMatchGroups).map { ($0.path, $0.ranges) })
                        for path in paths {
                            let projected = lookup.bindingProjection?.projectedLogicalDisplayPath(forPhysicalPath: path) ?? path
                            if let lines = ranges[projected] { slices[path] = lines }
                        }
                    }
                    return try await applyHostReadSelection(connection, snapshot: snapshot, validateResources: validateResources, lookup: lookup, files: paths, slices: slices)
                }
            ), hostExecutionTab: { snapshot, connection in
                if let runID = connection.runID,
                   let discovery = route.contextBuilderRuns[runID] as? AppHostContextBuilderRun,
                   discovery.hostObjectID == hostObjectID,
                   discovery.admits(connection.connectionID),
                   connection.writerAtBinding == discovery.originCommandIdentity
                {
                    return discovery.tab
                }
                guard snapshot.document.workspaceID == connection.context.workspaceID,
                      snapshot.health != .removed,
                      route.fileReadConnectionIsCurrent(connection),
                      let sessionID = connection.lookupSource.activeAgentSessionID,
                      connection.runID != nil
                else { return nil }
                if let savedCarrierTab {
                    guard connection.savedCarrierSessionID == savedCarrierTab.activeAgentSessionID,
                          connection.context.contextID == savedCarrierTab.id,
                          sessionID == savedCarrierTab.activeAgentSessionID
                    else { return nil }
                    let hasContext = snapshot.contexts.contains {
                        $0.metadata.identity.contextID == savedCarrierTab.id && $0.health != .removed
                    }
                    if hasContext { return savedCarrierTab }
                    guard let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
                          workspace.composeTabs.contains(where: { $0.id == savedCarrierTab.id })
                          || workspace.stashedTabs.contains(where: { $0.tab.id == savedCarrierTab.id })
                    else { return nil }
                    return savedCarrierTab
                }
                guard connection.savedCarrierSessionID == nil else { return nil }
                let tabID = connection.context.contextID
                let matches = snapshot.contexts.filter { $0.metadata.identity.contextID == tabID && $0.health != .removed }
                guard matches.count == 1, let carrier = matches.first,
                      let tab = try? JSONDecoder().decode(ComposeTabState.self, from: carrier.metadata.documentBytes),
                      tab.id == tabID, tab.activeAgentSessionID == sessionID
                else { return nil }
                return tab
            })
        }
    }

    func executeHostSelection(
        args: [String: Value], invocation: ToolInvocationContext
    ) async throws -> Value {
        let op = (args["op"]?.stringValue ?? "get").lowercased()
        let mode = (args["mode"]?.stringValue ?? "full").lowercased()
        try MCPSelectionArguments.rejectRemovedCodeMapRequest(op: op, mode: mode)
        guard ["get", "clear", "set", "preview", "add", "remove"].contains(op) else {
            throw MCPError.invalidParams("Unsupported op '\(op)' for manage_selection when tab context is active")
        }
        guard ["full", "slices"].contains(mode) else { throw MCPError.invalidParams("Unknown selection mode") }
        guard let activation = workspaceActivation else { throw MCPFileToolAuthorityFailure.unavailable }
        let origin = try await captureHostFileInvocation(invocation)
        let advertisements = origin.discovery?.gitArtifactAdvertisements ?? activation.gitArtifactAdvertisements
        let tab = origin.tab
        let store = origin.lease.resources.files
        let lookup = origin.lookup
        if op != "get" { _ = await store.awaitAppliedIngress(rootScope: lookup.rootScope) }
        try Task.checkCancellation()
        let physical = lookup.physicalizeSelection(tab.selection)
        let input = MCPSelectionArguments.parse(
            rawPaths: args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? [], slicesValue: args["slices"]
        )
        let isArtifact = { (path: String) in path == "_git_data" || path.hasPrefix("_git_data/") }
        let artifacts: MCPManageSelectionArtifactResolution?
        if ["set", "add", "preview", "remove"].contains(op),
           input.paths.contains(where: isArtifact) || input.sliceInputs.contains(where: { isArtifact($0.path) })
        {
            let capability = try await hostGitArtifactCapability(for: origin)
            let resolved = await MCPManageSelectionArtifactResolver(store: store, registry: advertisements).resolve(.init(
                paths: input.paths, sliceInputs: input.sliceInputs, use: op == "remove" ? .remove : .insert, mode: mode,
                physicalSelection: physical, identity: .init(workspaceID: origin.command.identity.workspaceID, tabID: tab.id),
                capability: capability
            ))
            artifacts = resolved
        } else { artifacts = nil }
        let selection = try await MCPSelectionArguments.applying(
            op: op, mode: mode, strict: args["strict"]?.boolValue == true, to: physical, inputs: input,
            artifacts: artifacts, lookup: lookup, service: .init(store: store)
        ) { paths, _ in "No selection inputs resolved: " + paths.joined(separator: ", ") }
        let validatesOrigin: @AgentSessionActor @Sendable () async -> Bool = {
            if let fence = artifacts?.fence, await !fence.isCurrent(in: store, advertisements: advertisements) { return false }
            do { try await origin.requireCurrent()
                return true
            } catch { return false }
        }
        guard await validatesOrigin() else { throw MCPFileToolAuthorityFailure.superseded }
        let next = lookup.logicalizeSelection(selection.selection)
        let view = args["view"]?.stringValue?.lowercased() ?? "summary"
        var include: Set = ["selection", "tokens"]
        if view == "content" { include.insert("files") }
        let display: FilePathDisplay = args["path_display"]?.stringValue == "full" ? .full : .relative
        let rendered: ToolResultDTOs.PromptContextDTO
        if let discovery = origin.discovery {
            rendered = try await discovery.render(selection: next, include: include, display: display)
        } else {
            let workspace = try WorkspaceModel.sessionWorkspace(from: origin.lease.snapshot.document)
            let source = try await origin.freezeOracleReviewSource(workspace: workspace, storageDirectory: route.workspaceStorageDirectory)
            let gitContext = source.reviewGitContext.capturingCompleteDiffRoot(source.reviewGitContext.completeDiffRootPath.map(GitRepoRootAuthorization.canonicalPath))
            let copyContext = try await origin.copyContext(workspace: workspace)
            rendered = try await copyContext.render(
                selection: next,
                prompt: tab.contextOverrides.useOverridePrompt ? tab.contextOverrides.overridePromptText : tab.promptText,
                tabID: tab.id,
                files: store,
                lookup: lookup,
                reviewGitContext: gitContext,
                include: include,
                display: display
            )
        }
        guard await validatesOrigin() else { throw MCPFileToolAuthorityFailure.superseded }
        if op != "preview", op != "get", next != tab.selection {
            let current = try await origin.currentWorkspace()
            _ = try await commitToolSelection(
                next, origin: origin, in: current, validatesOrigin: validatesOrigin
            )
        }
        return try Value(rendered.selectionReply(status: op == "preview" ? "preview" : "ok", invalid: selection.invalid))
    }

    func commitToolSelection(
        _ selection: StoredSelection,
        origin: HostFileInvocation, in snapshot: DomainWorkspaceSnapshot,
        validatesOrigin: @escaping @AgentSessionActor @Sendable () async -> Bool
    ) async throws -> DomainWorkspaceSnapshot? {
        guard let activation = workspaceActivation else { throw MCPFileToolAuthorityFailure.superseded }
        if let discovery = origin.discovery {
            guard await validatesOrigin() else { throw MCPFileToolAuthorityFailure.superseded }
            try await discovery.commitStagedSelection(
                selection, replacing: origin.tab.selection, connectionID: origin.connection.connectionID
            )
            return nil
        }
        return try await activation.commitHostSelection(selection, replacing: origin.tab.selection, in: snapshot, command: origin.command, connectionID: origin.connection.connectionID, validatesOrigin: validatesOrigin)
    }

    private func hostSelectionOriginIsCurrent(
        _ invocation: ToolInvocationContext, connection: MCPHostRouteResources.FileReadConnection,
        command: AgentSessionRuntimeStore.Command
    ) async -> Bool {
        guard await ServerNetworkManager.shared.validateToolInvocationContext(
            invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
        ) else { return false }
        return !Task.isCancelled && hostFileCommand(connection)?.identity == command.identity
    }

    private func applyHostReadSelection(
        _ connection: MCPHostRouteResources.FileReadConnection, snapshot: DomainWorkspaceSnapshot,
        validateResources: MCPFileReadResources.ReadResourceCheck, lookup: WorkspaceLookupContext,
        files: [String], slices additions: [String: [LineRange]]
    ) async throws -> DomainWorkspaceSnapshot? {
        if route.discoveryRun(connection) != nil { return nil }
        guard let invocation = MCPInvocationContextBridge.current,
              invocation.connectionID == connection.connectionID,
              let original = hostFileCommand(connection), let activation = workspaceActivation
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let purpose = await ServerNetworkManager.shared.runPurpose(for: connection.connectionID)
        guard AutoSliceSelection.shouldApply(purpose: purpose, hasVirtualContext: true) else { return nil }
        let validatesOrigin: @AgentSessionActor @Sendable () async -> Bool = {
            guard await self.hostSelectionOriginIsCurrent(invocation, connection: connection, command: original) else { return false }
            do { try await validateResources() }
            catch { return false }
            return self.hostFileCommand(connection)?.identity == original.identity
        }
        guard await validatesOrigin(), let tab = activation.executionTab(in: snapshot, command: original) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let next = lookup.logicalizeSelection(
            lookup.physicalizeSelection(tab.selection).addingRead(files: files, slices: additions)
        )
        return try await activation.commitHostSelection(
            next, replacing: tab.selection, in: snapshot, command: original,
            connectionID: connection.connectionID, validatesOrigin: validatesOrigin
        )
    }
}
