import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptShared

/// Resolves an external creation destination without borrowing an Agent run or its Full Access.
struct ExternalSessionWorkspace {
    typealias Failure = AgentsMapDirectSendRouting.CaptureFailure
    typealias FolderPlan = DomainWorkspaceAuthorityClient.AgentFolderPlan

    let id: UUID
    let folderPlan: FolderPlan?

    typealias Preparation = Result<(plan: ExternalSessionWorkspace, roots: [String]?), Failure>

    static func create(
        _ request: ExternalSessionCreation.Request, epoch: UUID, store: DomainWorkspaceStore,
        whileConnected: @Sendable (@escaping @Sendable () async -> Preparation) async -> Preparation? = { await $0() },
        admitted: @escaping @Sendable () async -> Bool
    ) async -> ExternalSessionCreation.Result {
        let prepared = await whileConnected { await prepare(request, store: store, admitted: admitted) }
        switch prepared ?? .failure(.init(.unauthorized)) {
        case let .failure(error):
            return .init(key: request.key, status: .refused, reason: .init(error.code, acceptanceUnknown: error.code == .outcomeUnknown))
        case let .success((plan, roots)):
            // The ledger owns the configured save, dispatch and receipt after the final admission check.
            return await AgentsMapDirectSendRouting.createResident(
                request, workspaceID: plan.id, epoch: epoch, folder: plan.folderPlan?.folder, expectedRoots: roots, admitted: admitted
            )
        }
    }

    private static func prepare(
        _ request: ExternalSessionCreation.Request, store: DomainWorkspaceStore, admitted: @escaping @Sendable () async -> Bool
    ) async -> Preparation {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let current: @Sendable () -> Bool = { !Task.isCancelled && !cancelled.withLock { $0 } }
        return await withTaskCancellationHandler {
            do {
                guard current(), await admitted() else { throw Failure(.unauthorized) }
                if let modelID = request.modelID {
                    guard let parsed = AgentModelSelectionID.parse(modelID), let provider = AgentProviderKind(rawValue: parsed.agentRaw),
                          provider.switchedOffMessage == nil else { throw Failure(.modelUnavailable) }
                }
                // Read-only planning has no window origin. Only the reviewed presenter's client can write.
                let plan = try await resolve(request, catalog: .init(store: store, windowID: 0))
                let active = await AgentsMapDirectSendRouting.hasCreationHost(workspaceID: plan.id)
                var roots = plan.folderPlan?.destination?.repoPaths
                if !active, plan.folderPlan?.creation == nil,
                   let visible = MCPRoutingInventory.shared.snapshot.windows.first(where: { !$0.isClosing && $0.workspaceID == plan.id })
                {
                    try await WindowState.awaitExternalSessionHost(windowID: visible.windowID, workspaceID: plan.id)
                } else if !active || plan.folderPlan?.creation != nil {
                    guard request.openWorkspace else { throw Failure(.workspaceNotActive) }
                    guard current(), await admitted() else { throw Failure(.unauthorized) }
                    guard let window = try? await WindowState.sharedMCPWindowRouting.resolveWorkspaceApprovalWindow(
                        requestedWindowID: nil, openInNewWindow: true
                    ) else { throw Failure(.approvalUnavailable) }
                    roots = try await window.openExternalSessionWorkspace(plan, request: request, isCurrent: current, admitted: admitted) { claim in
                        cancelled.withLock { !$0 && claim() }
                    }
                }
                guard current() else { throw Failure(.unauthorized) }
                return .success((plan, roots))
            } catch let error as Failure {
                return .failure(error)
            } catch {
                return .failure(.init(.outcomeUnknown))
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func resolve(
        _ request: ExternalSessionCreation.Request, catalog: DomainWorkspaceAuthorityClient
    ) async throws -> Self {
        guard !request.retry else { throw Failure(.outcomeUnknown) }
        if let id = request.workspaceID { return Self(id: id, folderPlan: nil) }
        guard let folder = request.folder, case let .success(plan) = await catalog.planAgentFolder(folder) else {
            throw Failure(.workspaceUnavailable)
        }
        guard plan.matches.count <= 1 else { throw Failure(.workspaceAmbiguous) }
        guard let destination = plan.destination else { throw Failure(.workspaceUnavailable) }
        return Self(id: destination.id, folderPlan: plan)
    }
}

extension WindowState {
    static func awaitExternalSessionHost(windowID: Int, workspaceID: UUID) async throws {
        guard let window = WindowStatesManager.shared.window(withID: windowID),
              window.nsWindow != nil, !window.isClosing, window.workspaceManager.activeWorkspaceID == workspaceID,
              await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceID),
              window.workspaceManager.activeWorkspaceID == workspaceID, !window.isClosing
        else { throw ExternalSessionWorkspace.Failure(.targetChanged) }
        guard !window.mcpServer.windowToolsExplicitlyDisabled else { throw ExternalSessionWorkspace.Failure(.windowToolsDisabled) }
    }

    /// The physical window chosen by resolveWorkspaceApprovalWindow owns only this one review.
    func openExternalSessionWorkspace(
        _ plan: ExternalSessionWorkspace, request: ExternalSessionCreation.Request,
        isCurrent: @escaping @Sendable () -> Bool,
        admitted: @escaping @Sendable () async -> Bool,
        claimDispatch: @escaping @Sendable (@Sendable () -> Bool) -> Bool
    ) async throws -> [String] {
        typealias Failure = ExternalSessionWorkspace.Failure
        guard request.openWorkspace, !request.retry, isCurrent() else { throw Failure(.workspaceNotActive) }
        let routing = WindowState.sharedMCPWindowRouting
        let window = self
        let id = plan.id
        let folderPlan = plan.folderPlan
        guard let presenter = window.nsWindow, let client = window.workspaceManager.domainWorkspaceAuthorityClient
        else { throw Failure(.approvalUnavailable) }
        func eligible() -> Bool {
            !Task.isCancelled && isCurrent() && !MCPRoutingInventory.shared.snapshot.isTerminating
                && !window.isClosing && window.nsWindow === presenter && !window.mcpServer.windowToolsExplicitlyDisabled
        }
        guard eligible() else { throw Failure(.unauthorized) }
        let destination: WorkspaceModel.AgentOpenDestination
        if let proposed = folderPlan?.destination {
            destination = proposed
        } else {
            guard let saved = await routing.savedWorkspaceForAgentOpen(id: id, source: window, client: client) else {
                throw Failure(.workspaceUnavailable)
            }
            destination = saved.agentOpenDestination
        }
        guard eligible(), destination.id == id else { throw Failure(.targetChanged) }
        let approval = WorkspaceApprovalRequest(
            clientID: "Local client", operation: .openWorkspace, workspaceName: destination.name, workspaceID: id,
            folderPath: folderPlan?.creation == nil ? nil : folderPlan?.folder.path,
            workspaceRoots: destination.repoPaths, windowID: window.windowID,
            externalSession: request.message == nil ? .idle : .sendMessage
        )
        let decision = await OverseerWorkspaceOpen.awaitWorkspaceOpenApproval(approval) { eligible() }
        guard eligible(), await admitted(), eligible(), let decision else { throw Failure(.approvalUnavailable) }
        switch decision {
        case .approved(alwaysAllow: false): break
        case .timeout: throw Failure(.confirmationExpired)
        case .denied, .approved: throw Failure(.declined)
        }
        if let folderPlan {
            let resolved = try await client.resolveAgentFolder(folderPlan.folder.input, approved: folderPlan, fileURL: {
                window.workspaceManager.workspaceFileURL(for: $0)
            }, canDispatch: { eligible() })
            guard case let .resolved(actual) = resolved, actual == id else { throw Failure(.targetChanged) }
        }
        await routing.waitForAgentWorkspaceRestore(id: id)
        guard eligible(), let current = await routing.savedWorkspaceForAgentOpen(id: id, source: window, client: client),
              current.agentOpenDestination == destination, await WorkspaceManagerViewModel.agentOpenRootsExist(current.repoPaths)
        else { throw Failure(.workspaceUnavailable) }
        if let folderPlan {
            guard case let .success(check) = await client.planAgentFolder(folderPlan.folder.input),
                  check.folder == folderPlan.folder, check.destination == destination, check.creation == nil
            else {
                throw Failure(.targetChanged)
            }
        }
        guard eligible(), await admitted(), eligible() else { throw Failure(.unauthorized) }
        let result = try await routing.ensureAgentWorkspaceWindow(
            current, sourceWindowID: window.windowID, agentFolder: folderPlan?.folder,
            canDispatch: { eligible() }, claimDispatch: { claimDispatch($0) }
        )
        guard eligible() else { throw Failure(.unauthorized) }
        switch result {
        case let .opened(windowID), let .alreadyOpen(windowID):
            try await Self.awaitExternalSessionHost(windowID: windowID, workspaceID: id)
            guard eligible() else { throw Failure(.unauthorized) }
            return destination.repoPaths
        case .unconfirmed: throw Failure(.windowOpenUnconfirmed)
        case .ineligible: throw Failure(.unauthorized)
        case .failed: throw Failure(.workspaceUnavailable)
        }
    }
}
