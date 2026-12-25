import Foundation
import os

/// The windows a tool call can be routed to, readable from any thread.
///
/// `WindowStatesManager` is the only writer. It republishes in the same main-actor turn as each
/// change, so a reader never waits for the main thread. Read `snapshot` once per decision, and read
/// it again before saving anything that depends on that decision.
final class MCPRoutingInventory: Sendable {
    /// Written by `WindowStatesManager.shared`; every other manager keeps its own.
    static let shared = MCPRoutingInventory()

    struct Window {
        let windowID: Int
        let windowIdentity: ObjectIdentifier
        let serverIdentity: ObjectIdentifier
        /// Everything the window has loaded. Sharing the array costs no copy.
        let workspaces: [WorkspaceModel]
        /// The active workspace.
        let workspaceID: UUID?
        /// Present only while the number was assigned for `workspaceID`.
        let workspaceInstanceNumber: Int?
        let toolsEnabled: Bool
        /// The switch as the user set it. `toolsEnabled` follows once registration succeeds.
        let toolsRequested: Bool
        let isClosing: Bool
        let isFocused: Bool
        /// Holds the window's run and connection mappings.
        let route: MCPHostRouteResources

        var activeWorkspace: WorkspaceModel? {
            workspaceID.flatMap { id in workspaces.first { $0.id == id } }
        }

        /// The active workspace, if it alone owns this tab. A stashed tab or a second owner refuses.
        func activeWorkspace(owningTab tabID: UUID) -> WorkspaceModel? {
            var owner: WorkspaceModel?
            for workspace in workspaces where workspace.consolidatedIntoWorkspaceID == nil {
                guard !workspace.stashedTabs.contains(where: { $0.tab.id == tabID }) else { return nil }
                for tab in workspace.composeTabs where tab.id == tabID {
                    guard owner == nil else { return nil }
                    owner = workspace
                }
            }
            return owner?.id == workspaceID ? owner : nil
        }

        /// The tab this window has bound the connection to.
        func boundTab(for connectionID: UUID) -> MCPConnectionBindingSnapshot? {
            guard let context = route.runRouteBindings.tabContextByConnectionID[connectionID],
                  context.windowID == windowID else { return nil }
            let workspace = workspaces.first { $0.id == context.workspaceID }
            let tab = workspaces.lazy.flatMap(\.composeTabs).first { $0.id == context.tabID }
            return MCPConnectionBindingSnapshot(
                windowID: context.windowID, tabID: context.tabID, workspaceID: context.workspaceID,
                workspaceName: workspace?.name, tabName: tab?.name ?? context.tabName, repoPaths: workspace?.repoPaths ?? [],
                explicitlyBound: context.explicitlyBound, runID: context.runID
            )
        }
    }

    struct Snapshot {
        var windows: [Window] = []
        /// Open scenes, including one whose window doesn't exist yet and so isn't in `windows`.
        var sceneCount = 0
        /// False while a saved window can still appear.
        var isComplete = true
        var isTerminating = false

        var hasSoleScene: Bool {
            isComplete && sceneCount == 1
        }

        var isMultiWindow: Bool {
            !isComplete || sceneCount > 1
        }

        /// The window to use when the caller named none and only one is open. A closing window keeps
        /// its tools on for a moment and can still be listed first.
        var openToolWindow: Window? {
            windows.first { $0.toolsEnabled && !$0.isClosing }
        }

        func window(withID id: Int) -> Window? {
            windows.first { $0.windowID == id }
        }

        /// Agent routes also refuse a closing window, a repeated ID and a quitting app.
        func agentWindow(withID id: Int) -> Window? {
            let matches = windows.filter { $0.windowID == id }
            guard !isTerminating, matches.count == 1, !matches[0].isClosing else { return nil }
            return matches[0]
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    var snapshot: Snapshot {
        state.withLock { $0 }
    }

    func publish(_ snapshot: Snapshot) {
        state.withLock { $0 = snapshot }
    }
}
