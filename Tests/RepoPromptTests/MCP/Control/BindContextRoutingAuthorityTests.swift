import AppKit
import Darwin
import Foundation
import MCP
@testable import RepoPromptApp
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import SwiftUI
import XCTest

final class BindContextRoutingAuthorityTests: XCTestCase {
    func testRoutingSummaryInitializerDefaultsDoNotMakeDecodeKeysOptional() throws {
        let workspaceID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let tabID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let paths = ["/fixture/a", "/fixture/b", "/fixture/c", "/fixture/d"]
        let workspace = MCPWorkspaceSummary(
            id: workspaceID,
            name: "Routing Workspace",
            allRepoPaths: paths,
            showingWindowIDs: [7]
        )
        XCTAssertEqual(workspace.rootCount, 4)
        XCTAssertEqual(workspace.repoPaths, ["/fixture/a", "/fixture/b", "/fixture/c"])
        XCTAssertFalse(workspace.isHidden)

        let tab = MCPComposeTabSummary(
            id: tabID,
            name: "Routing Tab",
            workspaceID: workspaceID,
            workspaceName: "Routing Workspace",
            windowID: 7,
            isActive: true,
            isBoundForClient: false,
            totalFileCount: 4,
            sampleFileNames: ["a.swift", "b.swift"]
        )
        XCTAssertEqual(tab.contextID, tabID)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let workspaceData = try encoder.encode(workspace)
        XCTAssertEqual(try decoder.decode(MCPWorkspaceSummary.self, from: workspaceData), workspace)
        var workspaceJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: workspaceData) as? [String: Any])
        XCTAssertEqual(workspaceJSON.removeValue(forKey: "is_hidden") as? Bool, false)
        let missingHiddenData = try JSONSerialization.data(withJSONObject: workspaceJSON)
        XCTAssertThrowsError(try decoder.decode(MCPWorkspaceSummary.self, from: missingHiddenData)) { error in
            guard case let DecodingError.keyNotFound(key, context) = error else {
                XCTFail("Expected required is_hidden key failure, got \(error)")
                return
            }
            XCTAssertEqual(key.stringValue, "is_hidden")
            XCTAssertTrue(context.codingPath.isEmpty)
        }

        let tabData = try encoder.encode(tab)
        XCTAssertEqual(try decoder.decode(MCPComposeTabSummary.self, from: tabData), tab)
        var tabJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tabData) as? [String: Any])
        XCTAssertEqual(tabJSON.removeValue(forKey: "context_id") as? String, tabID.uuidString)
        let missingContextData = try JSONSerialization.data(withJSONObject: tabJSON)
        XCTAssertThrowsError(try decoder.decode(MCPComposeTabSummary.self, from: missingContextData)) { error in
            guard case let DecodingError.keyNotFound(key, context) = error else {
                XCTFail("Expected required context_id key failure, got \(error)")
                return
            }
            XCTAssertEqual(key.stringValue, "context_id")
            XCTAssertTrue(context.codingPath.isEmpty)
        }
    }

    func testRoutingResponsesPreserveWireKeysAndNilOmission() throws {
        func assertWire<T: Codable>(_ value: T, expectedJSON: String) throws -> T {
            let encoded = try JSONEncoder().encode(value)
            let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let expected = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(expectedJSON.utf8)) as? [String: Any]
            )
            XCTAssertEqual(Set(actual.keys), Set(expected.keys))
            XCTAssertEqual(actual as NSDictionary, expected as NSDictionary)
            let decoded = try JSONDecoder().decode(T.self, from: encoded)
            let roundTrip = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
            )
            XCTAssertEqual(roundTrip as NSDictionary, expected as NSDictionary)
            return decoded
        }

        let workspaceID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let tabID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let contextID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        let workspace = MCPWorkspaceSummary(
            id: workspaceID,
            name: "Routing Workspace",
            allRepoPaths: ["/fixture/a", "/fixture/b", "/fixture/c", "/fixture/d"],
            showingWindowIDs: [7, 9],
            isHidden: true
        )
        let composeTab = MCPComposeTabSummary(
            id: tabID,
            contextID: contextID,
            name: "Routing Tab",
            workspaceID: workspaceID,
            workspaceName: "Routing Workspace",
            windowID: 7,
            isActive: true,
            isBoundForClient: false,
            totalFileCount: 4,
            sampleFileNames: ["a.swift", "b.swift"]
        )
        let manage = ManageWorkspacesResponse(
            action: "create",
            workspaces: [workspace],
            tabs: [composeTab],
            status: "created",
            windowID: 7,
            closedWindowID: 9
        )
        let decodedManage = try assertWire(manage, expectedJSON: """
        {
          "action": "create",
          "workspaces": [{
            "id": "00000000-0000-0000-0000-000000000001",
            "name": "Routing Workspace",
            "root_count": 4,
            "repo_paths": ["/fixture/a", "/fixture/b", "/fixture/c"],
            "showing_window_ids": [7, 9],
            "is_hidden": true
          }],
          "tabs": [{
            "id": "00000000-0000-0000-0000-000000000002",
            "context_id": "00000000-0000-0000-0000-000000000003",
            "name": "Routing Tab",
            "workspace_id": "00000000-0000-0000-0000-000000000001",
            "workspace_name": "Routing Workspace",
            "window_id": 7,
            "is_active": true,
            "is_bound_for_client": false,
            "total_file_count": 4,
            "sample_file_names": ["a.swift", "b.swift"]
          }],
          "status": "created",
          "window_id": 7,
          "closed_window_id": 9
        }
        """)
        XCTAssertEqual(decodedManage.action, "create")
        XCTAssertEqual(decodedManage.workspaces, [workspace])
        XCTAssertEqual(decodedManage.tabs, [composeTab])
        XCTAssertEqual(decodedManage.status, "created")
        XCTAssertEqual(decodedManage.windowID, 7)
        XCTAssertEqual(decodedManage.closedWindowID, 9)

        let minimalManage = try assertWire(
            ManageWorkspacesResponse(action: "list", workspaces: nil, status: nil),
            expectedJSON: """
            {"action": "list"}
            """
        )
        XCTAssertEqual(minimalManage.action, "list")
        XCTAssertNil(minimalManage.workspaces)
        XCTAssertNil(minimalManage.tabs)
        XCTAssertNil(minimalManage.status)
        XCTAssertNil(minimalManage.windowID)
        XCTAssertNil(minimalManage.closedWindowID)

        let boundTab = MCPBindContextTabSummary(
            contextID: contextID,
            name: "Bound Tab",
            workspaceID: workspaceID,
            workspaceName: "Routing Workspace",
            isActive: true,
            isBound: false,
            repoPaths: ["/fixture/a"]
        )
        let window = MCPBindContextWindowSummary(
            windowID: 7,
            isCurrentWindow: true,
            workspace: MCPBindContextWorkspaceSummary(id: workspaceID, name: "Routing Workspace"),
            activeContextID: contextID,
            tabs: [boundTab]
        )
        let binding = MCPBindContextBindingSummary(
            bindingKind: "tab_context",
            windowID: 7,
            contextID: contextID,
            workspaceID: workspaceID,
            workspaceName: "Routing Workspace",
            tabName: "Bound Tab",
            repoPaths: ["/fixture/a"],
            explicit: true,
            runScoped: false
        )
        let unbound = MCPBindContextBindingSummary(
            bindingKind: "unbound",
            windowID: nil,
            contextID: nil,
            workspaceID: nil,
            workspaceName: nil,
            tabName: nil,
            repoPaths: [],
            explicit: false,
            runScoped: false
        )
        let response = BindContextResponse(
            windows: [window],
            binding: binding,
            changed: true,
            previousBinding: unbound,
            matchedBy: "working_dirs",
            createdTab: false,
            createdWorkspace: true,
            normalizedWorkingDirs: ["/fixture/a"],
            note: "Bound with frozen routing",
            error: "Authority unavailable",
            errorCode: "workspace_authority_unavailable",
            retryable: true,
            retryAfterMilliseconds: 1000
        )
        let decodedResponse = try assertWire(response, expectedJSON: """
        {
          "windows": [{
            "window_id": 7,
            "is_current_window": true,
            "workspace": {
              "id": "00000000-0000-0000-0000-000000000001",
              "name": "Routing Workspace"
            },
            "active_context_id": "00000000-0000-0000-0000-000000000003",
            "tabs": [{
              "context_id": "00000000-0000-0000-0000-000000000003",
              "name": "Bound Tab",
              "workspace_id": "00000000-0000-0000-0000-000000000001",
              "workspace_name": "Routing Workspace",
              "is_active": true,
              "is_bound": false,
              "repo_paths": ["/fixture/a"]
            }]
          }],
          "binding": {
            "binding_kind": "tab_context",
            "window_id": 7,
            "context_id": "00000000-0000-0000-0000-000000000003",
            "workspace_id": "00000000-0000-0000-0000-000000000001",
            "workspace_name": "Routing Workspace",
            "tab_name": "Bound Tab",
            "repo_paths": ["/fixture/a"],
            "explicit": true,
            "run_scoped": false
          },
          "changed": true,
          "previous_binding": {
            "binding_kind": "unbound",
            "repo_paths": [],
            "explicit": false,
            "run_scoped": false
          },
          "matched_by": "working_dirs",
          "created_tab": false,
          "created_workspace": true,
          "normalized_working_dirs": ["/fixture/a"],
          "note": "Bound with frozen routing",
          "error": "Authority unavailable",
          "error_code": "workspace_authority_unavailable",
          "retryable": true,
          "retry_after_ms": 1000
        }
        """)
        XCTAssertEqual(decodedResponse.windows, [window])
        XCTAssertEqual(decodedResponse.binding, binding)
        XCTAssertEqual(decodedResponse.changed, true)
        XCTAssertEqual(decodedResponse.previousBinding, unbound)
        XCTAssertEqual(decodedResponse.matchedBy, "working_dirs")
        XCTAssertEqual(decodedResponse.createdTab, false)
        XCTAssertEqual(decodedResponse.createdWorkspace, true)
        XCTAssertEqual(decodedResponse.normalizedWorkingDirs, ["/fixture/a"])
        XCTAssertEqual(decodedResponse.note, "Bound with frozen routing")
        XCTAssertEqual(decodedResponse.error, "Authority unavailable")
        XCTAssertEqual(decodedResponse.errorCode, "workspace_authority_unavailable")
        XCTAssertEqual(decodedResponse.retryable, true)
        XCTAssertEqual(decodedResponse.retryAfterMilliseconds, 1000)

        let minimalResponse = try assertWire(BindContextResponse(binding: unbound), expectedJSON: """
        {
          "binding": {
            "binding_kind": "unbound",
            "repo_paths": [],
            "explicit": false,
            "run_scoped": false
          }
        }
        """)
        XCTAssertEqual(minimalResponse.binding, unbound)
        XCTAssertNil(minimalResponse.windows)
        XCTAssertNil(minimalResponse.changed)
        XCTAssertNil(minimalResponse.previousBinding)
        XCTAssertNil(minimalResponse.matchedBy)
        XCTAssertNil(minimalResponse.createdTab)
        XCTAssertNil(minimalResponse.createdWorkspace)
        XCTAssertNil(minimalResponse.normalizedWorkingDirs)
        XCTAssertNil(minimalResponse.note)
        XCTAssertNil(minimalResponse.error)
        XCTAssertNil(minimalResponse.errorCode)
        XCTAssertNil(minimalResponse.retryable)
        XCTAssertNil(minimalResponse.retryAfterMilliseconds)

        let emptyWindow = MCPBindContextWindowSummary(
            windowID: 7,
            isCurrentWindow: false,
            workspace: nil,
            activeContextID: nil,
            tabs: []
        )
        XCTAssertEqual(try assertWire(emptyWindow, expectedJSON: """
        {"window_id": 7, "is_current_window": false, "tabs": []}
        """), emptyWindow)
    }

    func testBindContextSelectorPrecedenceAndConflictingPrimaryRejection() throws {
        let contextID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        let readCases: [(selectors: [String: Value], kind: String?, context: UUID?, dirs: [String], window: Int?)] = [
            (["context_id": .string(contextID.uuidString), "working_dirs": .array([.string("/fixture/a")]), "window_id": .int(7)], "context_id", contextID, ["/fixture/a"], 7),
            (["working_dirs": .array([.string("/fixture/a")]), "window_id": .int(7)], "working_dirs", nil, ["/fixture/a"], 7),
            (["window_id": .int(7)], "window_id", nil, [], 7),
            ([:], nil, nil, [], nil)
        ]
        for op in ["list", "status"] {
            for entry in readCases {
                var args = entry.selectors
                args["op"] = .string(op)
                let request = try WindowRoutingService.parseBindContextRequest(args)
                XCTAssertEqual(request.op.rawValue, op)
                XCTAssertEqual(request.matchKind?.rawValue, entry.kind)
                XCTAssertEqual(request.contextID, entry.context)
                XCTAssertEqual(request.workingDirs, entry.dirs)
                XCTAssertEqual(request.windowID, entry.window)
                XCTAssertFalse(request.createIfMissing)
                XCTAssertNil(request.tabName)
            }
        }

        let bindCases: [(selectors: [String: Value], kind: String, context: UUID?, dirs: [String])] = [
            (["context_id": .string(contextID.uuidString), "window_id": .int(7)], "context_id", contextID, []),
            (["working_dirs": .array([.string("/fixture/a")]), "window_id": .int(7)], "working_dirs", nil, ["/fixture/a"]),
            (["window_id": .int(7)], "window_id", nil, [])
        ]
        for entry in bindCases {
            var args = entry.selectors
            args["op"] = .string("bind")
            let request = try WindowRoutingService.parseBindContextRequest(args)
            XCTAssertEqual(request.op.rawValue, "bind")
            XCTAssertEqual(request.matchKind?.rawValue, entry.kind)
            XCTAssertEqual(request.contextID, entry.context)
            XCTAssertEqual(request.workingDirs, entry.dirs)
            XCTAssertEqual(request.windowID, 7)
            XCTAssertFalse(request.createIfMissing)
            XCTAssertNil(request.tabName)
        }

        let creatingRequest = try WindowRoutingService.parseBindContextRequest([
            "op": .string("bind"),
            "working_dirs": .array([.string("/fixture/a")]),
            "window_id": .int(7),
            "create_if_missing": .bool(true),
            "tab_name": .string("  New Tab  ")
        ])
        XCTAssertEqual(creatingRequest.op.rawValue, "bind")
        XCTAssertEqual(creatingRequest.matchKind?.rawValue, "working_dirs")
        XCTAssertNil(creatingRequest.contextID)
        XCTAssertEqual(creatingRequest.workingDirs, ["/fixture/a"])
        XCTAssertEqual(creatingRequest.windowID, 7)
        XCTAssertTrue(creatingRequest.createIfMissing)
        XCTAssertEqual(creatingRequest.tabName, "New Tab")

        XCTAssertThrowsError(try WindowRoutingService.parseBindContextRequest([
            "op": .string("bind"),
            "context_id": .string(contextID.uuidString),
            "working_dirs": .array([.string("/fixture/a")]),
            "window_id": .int(7)
        ])) { error in
            guard let mcpError = error as? MCPError, case let .invalidParams(message) = mcpError else {
                XCTFail("Expected conflicting-primary invalidParams, got \(error)")
                return
            }
            XCTAssertEqual(message, "bind_context op='bind' accepts exactly one primary selector: context_id, working_dirs, or window_id.")
        }
    }

    func testRunPurposeCodablePreservesRawCasesAndRejectsUnknown() throws {
        let cases: [(purpose: MCPRunPurpose, raw: String)] = [
            (.discoverRun, "discoverRun"),
            (.agentModeRun, "agentModeRun"),
            (.unknown, "unknown")
        ]
        for entry in cases {
            let expected = Data("\"\(entry.raw)\"".utf8)
            let encoded = try JSONEncoder().encode(entry.purpose)
            XCTAssertEqual(entry.purpose.rawValue, entry.raw)
            XCTAssertEqual(encoded, expected)
            XCTAssertEqual(try JSONDecoder().decode(MCPRunPurpose.self, from: expected), entry.purpose)
            XCTAssertEqual(try JSONDecoder().decode(MCPRunPurpose.self, from: encoded), entry.purpose)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(MCPRunPurpose.self, from: Data("\"futureRun\"".utf8))) { error in
            guard case let DecodingError.dataCorrupted(context) = error else {
                XCTFail("Expected unknown run-purpose dataCorrupted, got \(error)")
                return
            }
            XCTAssertTrue(context.codingPath.isEmpty)
        }
    }

    #if DEBUG
        @MainActor
        func testExplicitBindThenContextIDRoutedToolUsesSameCompositeContext() async throws {
            let rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("repoprompt-bind-routing-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            addTeardownBlock {
                try? FileManager.default.removeItem(at: rootURL)
            }

            let contextID = UUID()
            let staleMatch = workspace(name: "Stored Target", root: rootURL.path, contextID: contextID)
            let unrelated = workspace(
                name: "Active Unrelated",
                root: rootURL.appendingPathComponent("unrelated").path,
                contextID: UUID()
            )
            let activeTarget = workspace(name: "Active Target", root: rootURL.path, contextID: contextID)
            let replacementActive = workspace(
                name: "Replacement Active",
                root: rootURL.appendingPathComponent("replacement").path,
                contextID: UUID()
            )
            let orderedWindows = [makeWindowInstance(), makeWindowInstance()].sorted { $0.windowID < $1.windowID }
            let staleWindow = orderedWindows[0]
            let targetWindow = orderedWindows[1]
            try await configureWindow(staleWindow, activeWorkspace: unrelated, savedWorkspaces: [staleMatch])
            try await configureWindow(targetWindow, activeWorkspace: activeTarget)
            _ = installWindows(orderedWindows)
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let staleToolsEnabled = await staleWindow.mcpServer.setWindowToolsEnabled(true)
            let targetToolsEnabled = await targetWindow.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(staleToolsEnabled)
            XCTAssertTrue(targetToolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await staleWindow.mcpServer.setWindowToolsEnabled(false)
                _ = await targetWindow.mcpServer.setWindowToolsEnabled(false)
            }

            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let bindResult = try await connection.client.callTool(name: "bind_context", arguments: [
                "op": .string("bind"),
                "context_id": .string(contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(bindResult.isError, true, toolText(bindResult))

            let boundBeforeCall = targetWindow.mcpServer.connectionBindingSnapshot(
                route: targetWindow.mcpServer.routeResources,
                forConnection: connection.connectionID
            )
            XCTAssertEqual(boundBeforeCall.windowID, targetWindow.windowID)
            XCTAssertEqual(boundBeforeCall.workspaceID, activeTarget.id)
            XCTAssertEqual(boundBeforeCall.tabID, contextID)
            XCTAssertTrue(boundBeforeCall.explicitlyBound)
            XCTAssertNil(boundBeforeCall.runID)

            let routedResult = try await connection.client.callTool(name: "workspace_context", arguments: [
                "context_id": .string(contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(routedResult.isError, true, toolText(routedResult))

            try await configureWindow(
                targetWindow,
                activeWorkspace: replacementActive,
                savedWorkspaces: [activeTarget]
            )
            XCTAssertEqual(targetWindow.workspaceManager.activeWorkspaceID, replacementActive.id)

            let routedAfterWorkspaceSwitch = try await connection.client.callTool(
                name: "workspace_context",
                arguments: [
                    "context_id": .string(contextID.uuidString),
                    "_rawJSON": .bool(true)
                ]
            )
            XCTAssertNotEqual(
                routedAfterWorkspaceSwitch.isError,
                true,
                toolText(routedAfterWorkspaceSwitch)
            )

            let statusResult = try await connection.client.callTool(name: "bind_context", arguments: [
                "op": .string("status"),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(statusResult.isError, true, toolText(statusResult))
            let statusData = try XCTUnwrap(toolText(statusResult).data(using: .utf8))
            let status = try JSONDecoder().decode(BindContextResponse.self, from: statusData)
            XCTAssertEqual(status.binding.windowID, targetWindow.windowID)
            XCTAssertEqual(status.binding.workspaceID, activeTarget.id)
            XCTAssertEqual(status.binding.contextID, contextID)
            XCTAssertTrue(status.binding.explicit)
            XCTAssertFalse(status.binding.runScoped)

            let boundAfterCall = targetWindow.mcpServer.connectionBindingSnapshot(
                route: targetWindow.mcpServer.routeResources,
                forConnection: connection.connectionID
            )
            XCTAssertEqual(boundAfterCall.windowID, boundBeforeCall.windowID)
            XCTAssertEqual(boundAfterCall.workspaceID, boundBeforeCall.workspaceID)
            XCTAssertEqual(boundAfterCall.tabID, boundBeforeCall.tabID)
            XCTAssertTrue(boundAfterCall.explicitlyBound)
            XCTAssertEqual(staleWindow.workspaceManager.activeWorkspaceID, unrelated.id)

            await connection.cleanup()
            let networkManagerRunningAfterCleanup = await ServerNetworkManager.shared.isRunning()
            XCTAssertEqual(networkManagerRunningAfterCleanup, connection.wasNetworkManagerRunning)
        }
    #endif

    @MainActor
    func testUndrawnWindowsKeepLiveInventoryAndPassiveBindingWithoutFronting() async throws {
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        owner.restoreCoordinator.disable()
        let routing = WindowRoutingService(windowStates: owner, networkMgr: ServerNetworkManager.shared)
        let a = try agentDetailScene(in: owner)
        let b = try agentDetailScene(in: owner)
        let context = UUID()
        let enabled = workspace(name: "Enabled", root: "/fixture/enabled", contextID: context)
        let disabled = workspace(name: "Disabled", root: "/fixture/disabled", contextID: UUID())
        await seedAgentDetailWorkspace(enabled, in: a.state)
        await seedAgentDetailWorkspace(disabled, in: b.state)
        a.state.mcpServer.updateWindowToolsEnabled(true)
        defer { a.state.mcpServer.updateWindowToolsEnabled(false) }
        b.state.mcpServer.updateWindowToolsEnabled(false)
        XCTAssertEqual(owner.mcpEnabledWindowIDs(), [a.host.windowID])
        XCTAssertTrue(owner.routingInventoryComplete)
        XCTAssertThrowsError(try routing.resolveWindowForBinding(windowID: nil))
        XCTAssertTrue(try routing.resolveWindowForBinding(windowID: a.host.windowID) === a.state)
        let resolved = try routing.resolveContextIDBindTarget(
            contextID: context, windowID: a.host.windowID, connectionPreferredWindowID: nil
        )
        XCTAssertEqual(resolved.repoPaths, enabled.repoPaths)
        let binding = MCPBindContextBindingSummary(
            bindingKind: "tab_context", windowID: resolved.windowID, contextID: resolved.tabID,
            workspaceID: resolved.workspaceID, workspaceName: enabled.name, tabName: "Context",
            repoPaths: resolved.repoPaths, explicit: true, runScoped: false
        )
        func inventory() throws -> [MCPBindContextWindowSummary] {
            try routing.listBindContextWindows(filterWindowID: nil, currentWindowID: a.host.windowID, bindingSummary: binding) { id, _, _ in
                XCTAssertEqual(id, a.host.windowID)
                return "away"
            }
        }
        let rows = try inventory()
        XCTAssertEqual(rows.map(\.windowID), [a.host.windowID, b.host.windowID])
        XCTAssertEqual(rows.map(\.operatorPresence), [["state": "away"], nil])
        for (scene, workspace) in [(a, enabled), (b, disabled)] {
            let row = try XCTUnwrap(rows.first { $0.windowID == scene.host.windowID })
            XCTAssertNotEqual(row.dormant, true)
            XCTAssertEqual(row.isCurrentWindow, scene.state === a.state)
            XCTAssertEqual(row.workspace?.id, workspace.id)
            XCTAssertEqual(row.activeContextID, workspace.activeComposeTabID)
            XCTAssertEqual(row.tabs.map(\.contextID), workspace.composeTabs.map(\.id))
            XCTAssertEqual(row.tabs.first?.repoPaths, workspace.repoPaths)
            XCTAssertEqual(row.tabs.first?.isActive, true)
            XCTAssertEqual(row.tabs.first?.isBound, scene.state === a.state)
            XCTAssertNil(scene.host.presented)
            XCTAssertTrue(scene.host.awaitsFirstShow)
            XCTAssertEqual(scene.host.materializationCount, 1)
            XCTAssertEqual(scene.window.fronts + scene.window.restores, 0)
        }
        a.host.requestContent()
        XCTAssertFalse(a.host.awaitsFirstShow)
        XCTAssertTrue(b.host.awaitsFirstShow)
        XCTAssertEqual(try inventory(), rows)
        XCTAssertEqual(owner.mcpEnabledWindowIDs(), [a.host.windowID])
    }

    @MainActor
    func testPendingThirdClaimBlocksInferenceAcrossTwoLiveWindows() async throws {
        let deadline = AsyncStream<Void>.makeStream()
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            restoreConfiguration: .init(sleepForDeadline: { _ in
                for await _ in deadline.stream {}
            })
        )
        let contextID = UUID()
        let target = workspace(name: "Target", root: "/fixture/target", contextID: contextID)
        let first = try await makeWindow(activeWorkspace: target)
        let second = try await makeWindow(activeWorkspace: workspace(name: "Other", root: "/fixture/other", contextID: UUID()))
        let third = makeWindowInstance()
        addTeardownBlock { @MainActor in
            await first.tearDown()
            await second.tearDown()
            await third.tearDown()
        }
        owner.allWindows = [first, second]
        let routing = WindowRoutingService(windowStates: owner, networkMgr: ServerNetworkManager.shared)
        XCTAssertEqual(try routing.test_resolveContextIDBindTarget(contextID: contextID, connectionPreferredWindowID: nil).windowID, first.windowID)
        func assertExplicitOnly() {
            XCTAssertThrowsError(try routing.test_resolveContextIDBindTarget(contextID: contextID, connectionPreferredWindowID: nil))
            XCTAssertEqual(try routing.resolveContextIDBindTarget(contextID: contextID, windowID: first.windowID, connectionPreferredWindowID: nil).windowID, first.windowID)
        }

        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        defer { owner.restoreCoordinator.cancelForTermination() }
        var entry = WindowSessionEntry(
            windowKind: .standard, workspaceID: target.id, workspaceName: target.name,
            isEphemeral: false, primaryRepoPath: nil, lastFocused: false,
            workspaceInstanceNumber: 2, mcpToolsEnabled: true, isMiniaturized: false
        )
        entry.sceneID = UUID()
        owner.restoreCoordinator.finishLoading(entries: [entry])
        XCTAssertEqual(owner.routingSceneCount, 2)
        XCTAssertEqual(owner.restoreCoordinator.persistenceGate.pendingRestoreEntryCount, 1)
        assertExplicitOnly()

        // Hold the eager switch after assignment, when the last unclaimed row has gone.
        third.windowStatesManager = owner
        owner.allWindows = [first, second, third]
        var finish: (@MainActor () -> Void)?
        owner.restoreCoordinator.applyEntry = { _, _, _, completion in finish = completion }
        XCTAssertTrue(owner.restoreCoordinator.windowRegistered(windowID: third.windowID, intent: .nativeRestored, sceneID: entry.sceneID))
        XCTAssertEqual(owner.restoreCoordinator.persistenceGate.pendingRestoreEntryCount, 0)
        XCTAssertEqual(owner.restoreCoordinator.persistenceGate.restoringWindowIDs, [third.windowID])
        assertExplicitOnly()

        let admitted = await owner.restoreCoordinator.acquireDispatch(windowID: third.windowID)
        XCTAssertTrue(admitted)
        let complete = try XCTUnwrap(finish)
        _ = third.restoreLifetime.accept(entry, completion: complete)
        let dispatch = try XCTUnwrap(third.restoreLifetime.takePendingForDispatch())
        deadline.continuation.finish()
        try await AsyncTestWait.waitUntil("restore deadline fired") { owner.restoreCoordinator.deadlineExpired }
        XCTAssertFalse(owner.restoreCoordinator.persistenceGate.isRestoreInProgress)
        XCTAssertFalse(third.hasUnfinishedRestoreExecution)
        assertExplicitOnly()

        third.restoreLifetime.finishDispatch(acceptanceSequence: dispatch.acceptanceSequence)
        dispatch.completion?()
        owner.restoreCoordinator.releaseDispatch(windowID: third.windowID)
        XCTAssertEqual(try routing.test_resolveContextIDBindTarget(contextID: contextID, connectionPreferredWindowID: nil).windowID, first.windowID)

        // A failed catalog releases its completion but can still retry this entry.
        _ = third.restoreLifetime.accept(entry, completion: nil)
        _ = third.restoreLifetime.releasePendingCompletion()
        XCTAssertFalse(third.hasUnfinishedRestoreExecution)
        XCTAssertTrue(third.restoreLifetime.hasPendingEntry)
        assertExplicitOnly()
        _ = third.restoreLifetime.retirePending()
        XCTAssertEqual(try routing.test_resolveContextIDBindTarget(contextID: contextID, connectionPreferredWindowID: nil).windowID, first.windowID)
    }

    @MainActor
    func testListOmitsOperatorPresenceOnlyForMCPDisabledWindow() async throws {
        let enabled = try await makeWindow(activeWorkspace: workspace(name: "A", root: "/tmp/repoprompt-bind-a", contextID: UUID()))
        let disabled = try await makeWindow(activeWorkspace: workspace(name: "B", root: "/tmp/repoprompt-bind-b", contextID: UUID()))
        let routing = installWindows([enabled, disabled])
        enabled.mcpServer.updateWindowToolsEnabled(true)
        defer { enabled.mcpServer.updateWindowToolsEnabled(false) }
        disabled.mcpServer.updateWindowToolsEnabled(false)
        let binding = await routing.currentBindingSummary(for: nil)
        let rows = try routing.listBindContextWindows(
            filterWindowID: nil, currentWindowID: enabled.windowID, bindingSummary: binding
        ) { windowID, _, _ in
            XCTAssertEqual(windowID, enabled.windowID, "Disabled windows must not even sample presence")
            return "here"
        }
        let a = try XCTUnwrap(rows.first { $0.windowID == enabled.windowID })
        let b = try XCTUnwrap(rows.first { $0.windowID == disabled.windowID })
        XCTAssertEqual(a.operatorPresence, ["state": "here"])
        XCTAssertNil(b.operatorPresence)
    }

    @MainActor
    func testContextIDBindIgnoresPreferredInactiveWorkspaceMatch() async throws {
        let contextID = UUID()
        let target = workspace(name: "Target", root: "/tmp/repoprompt-bind-target", contextID: contextID)
        let unrelated = workspace(name: "Unrelated", root: "/tmp/repoprompt-bind-unrelated", contextID: UUID())
        let staleWindow = try await makeWindow(activeWorkspace: unrelated, savedWorkspaces: [target])
        let targetWindow = try await makeWindow(activeWorkspace: target)
        let service = installWindows([staleWindow, targetWindow])

        let resolved = try service.test_resolveContextIDBindTarget(
            contextID: contextID,
            connectionPreferredWindowID: staleWindow.windowID
        )

        XCTAssertEqual(resolved.windowID, targetWindow.windowID)
        XCTAssertEqual(resolved.workspaceID, target.id)
        XCTAssertEqual(resolved.tabID, contextID)
        XCTAssertEqual(resolved.repoPaths, target.repoPaths)
        XCTAssertEqual(staleWindow.workspaceManager.activeWorkspaceID, unrelated.id)
    }

    @MainActor
    func testContextIDBindDeterministicFallbackExcludesInactiveWorkspaceMatch() async throws {
        let contextID = UUID()
        let root = "/tmp/repoprompt-bind-target"
        let inactiveDuplicate = workspace(name: "Stored Target", root: root, contextID: contextID)
        let firstTarget = workspace(name: "First Active Target", root: root, contextID: contextID)
        let secondTarget = workspace(name: "Second Active Target", root: root, contextID: contextID)
        let unrelated = workspace(name: "Unrelated", root: "/tmp/repoprompt-bind-unrelated", contextID: UUID())
        let staleWindow = try await makeWindow(activeWorkspace: unrelated, savedWorkspaces: [inactiveDuplicate])
        let firstTargetWindow = try await makeWindow(activeWorkspace: firstTarget)
        let secondTargetWindow = try await makeWindow(activeWorkspace: secondTarget)
        let service = installWindows([staleWindow, firstTargetWindow, secondTargetWindow])
        let expectedWindow = try XCTUnwrap(
            [firstTargetWindow, secondTargetWindow].min { $0.windowID < $1.windowID }
        )
        let expectedWorkspace = expectedWindow.windowID == firstTargetWindow.windowID ? firstTarget : secondTarget

        let resolved = try service.test_resolveContextIDBindTarget(
            contextID: contextID,
            connectionPreferredWindowID: nil
        )

        XCTAssertEqual(resolved.windowID, expectedWindow.windowID)
        XCTAssertEqual(resolved.workspaceID, expectedWorkspace.id)
        XCTAssertEqual(resolved.tabID, contextID)
        XCTAssertEqual(resolved.repoPaths, expectedWorkspace.repoPaths)
        XCTAssertEqual(staleWindow.workspaceManager.activeWorkspaceID, unrelated.id)
    }

    @MainActor
    func testContextIDBindOnlyInactiveMatchFailsClosed() async throws {
        let contextID = UUID()
        let target = workspace(name: "Target", root: "/tmp/repoprompt-bind-target", contextID: contextID)
        let unrelated = workspace(name: "Unrelated", root: "/tmp/repoprompt-bind-unrelated", contextID: UUID())
        let staleWindow = try await makeWindow(activeWorkspace: unrelated, savedWorkspaces: [target])
        let service = installWindows([staleWindow])

        XCTAssertThrowsError(try service.test_resolveContextIDBindTarget(
            contextID: contextID,
            connectionPreferredWindowID: staleWindow.windowID
        )) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("No open RepoPrompt window actively shows context_id"), message)
        }
        XCTAssertEqual(staleWindow.workspaceManager.activeWorkspaceID, unrelated.id)
    }

    func testRoutingAndBindResolutionFinishWhileMainThreadIsBlocked() async throws {
        let contextID = UUID()
        let activeTarget = workspace(name: "OffMain Target", root: "/tmp/repoprompt-offmain-target", contextID: contextID)
        let otherWorkspace = workspace(name: "OffMain Other", root: "/tmp/repoprompt-offmain-other", contextID: UUID())
        let setup: @MainActor () async throws -> (WindowStatesManager, WindowState, WindowState) = {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            manager.restoreCoordinator.disable()
            let first = try await self.makeWindow(activeWorkspace: activeTarget)
            let second = try await self.makeWindow(activeWorkspace: otherWorkspace)
            first.windowStatesManager = manager
            second.windowStatesManager = manager
            manager.allWindows = [first, second]
            first.mcpServer.updateWindowToolsEnabled(true)
            second.mcpServer.updateWindowToolsEnabled(false)
            manager.publishRoutingInventory()
            return (manager, first, second)
        }
        let (owner, windowA, windowB) = try await setup()
        let windowAID = await windowA.windowID
        let windowBID = await windowB.windowID
        addTeardownBlock { @MainActor in
            windowA.mcpServer.updateWindowToolsEnabled(false)
            await windowA.tearDown()
            await windowB.tearDown()
        }

        let network = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
        let routing = WindowRoutingService(windowStates: owner, networkMgr: network)
        let connectionID = UUID()
        let mainBlocked = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        let mainFinished = DispatchSemaphore(value: 0)
        var didReleaseMain = false
        defer {
            if !didReleaseMain {
                releaseMain.signal()
            }
            _ = mainFinished.wait(timeout: .now() + .seconds(5))
        }

        DispatchQueue.main.async {
            mainBlocked.signal()
            _ = releaseMain.wait(timeout: .now() + .seconds(5))
            mainFinished.signal()
        }
        XCTAssertEqual(mainBlocked.wait(timeout: .now() + .seconds(5)), .success, "Main thread must enter blocked barrier")

        let offMainOutcome = try await Task.detached(priority: .userInitiated) { () async throws -> (Int, UUID, [Int], String?, [UUID: Set<Int>]) in
            XCTAssertFalse(Thread.isMainThread)
            let routable = try routing.routableWindow(windowID: windowAID)
            let resolved = try routing.resolveContextIDBindTarget(
                contextID: contextID,
                windowID: nil,
                connectionPreferredWindowID: nil
            )
            let binding = await routing.currentBindingSummary(for: connectionID)
            let rows = try routing.listBindContextWindows(
                filterWindowID: nil,
                currentWindowID: windowAID,
                bindingSummary: binding,
                presenceState: { _, _, _ in nil }
            )
            let note = routing.bindContextWindowNote(windowID: windowAID)
            let owners = routing.workspaceOwners()
            return (routable.windowID, resolved.tabID, rows.map(\.windowID), note, owners)
        }.value

        didReleaseMain = true
        releaseMain.signal()
        XCTAssertEqual(mainFinished.wait(timeout: .now() + .seconds(5)), .success)

        XCTAssertEqual(offMainOutcome.0, windowAID)
        XCTAssertEqual(offMainOutcome.1, contextID)
        XCTAssertEqual(offMainOutcome.2, [windowAID, windowBID])
        XCTAssertNil(offMainOutcome.3)
        XCTAssertEqual(offMainOutcome.4[activeTarget.id], [windowAID])
        XCTAssertEqual(offMainOutcome.4[otherWorkspace.id], [windowBID])
    }

    #if DEBUG
        @MainActor
        func testSecondWindowOpeningAfterSingleWindowReadRefusesAndSavesNothing() async throws {
            let first = try await makeWindow(activeWorkspace: workspace(name: "Sole", root: "/tmp/repoprompt-sole", contextID: UUID()))
            let second = try await makeWindow(activeWorkspace: workspace(name: "Second", root: "/tmp/repoprompt-second", contextID: UUID()))
            addTeardownBlock { @MainActor in
                _ = await first.mcpServer.setWindowToolsEnabled(false)
                await first.tearDown()
                await second.tearDown()
            }
            _ = installWindows([first])
            let enabled = await first.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            let network = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let gate = RoutingBarrierGate()
            let firstID = first.windowID
            let bindTask = Task {
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connection.connectionID) {
                    try await network.withValidatedWindowBinding(
                        windowID: firstID,
                        connectionID: connection.connectionID,
                        validateBeforeSave: {
                            let snapshot = MCPRoutingInventory.shared.snapshot
                            return snapshot.hasSoleScene && snapshot.window(withID: firstID)?.isClosing == false
                        }
                    ) {
                        await gate.enterAndWait()
                        return true
                    }
                }
            }
            await gate.waitUntilEntered()
            WindowStatesManager.shared.allWindows = [first, second]
            await gate.release()

            do {
                _ = try await bindTask.value
                XCTFail("Opening a second window after a single-window read must refuse and save nothing")
            } catch {}

            let selected = await network.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selected)
            let autoSaved = await network.setAutomaticConnectionWindowMapping(connection.connectionID, windowID: firstID)
            XCTAssertFalse(autoSaved)
            let selectedAfterAuto = await network.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selectedAfterAuto)
        }

        @MainActor
        func testOneOfTwoWindowsOnSameWorkspaceClosingMidCallInvalidatesOnlyClosingWindow() async throws {
            let sharedWorkspace = workspace(name: "Shared", root: "/tmp/repoprompt-shared-ws", contextID: UUID())
            let closing = try await makeWindow(activeWorkspace: sharedWorkspace)
            let staying = makeWindowInstance()
            staying.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = true
            try await configureWindow(staying, activeWorkspace: sharedWorkspace)
            addTeardownBlock { @MainActor in
                _ = await closing.mcpServer.setWindowToolsEnabled(false)
                _ = await staying.mcpServer.setWindowToolsEnabled(false)
                await closing.tearDown()
                await staying.tearDown()
            }
            _ = installWindows([closing, staying])
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let closingEnabled = await closing.mcpServer.setWindowToolsEnabled(true)
            let stayingEnabled = await staying.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(closingEnabled)
            XCTAssertTrue(stayingEnabled)

            let network = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            func makeContext(for window: WindowState) async throws -> ToolInvocationContext {
                let handle = try XCTUnwrap(window.mcpServer.routeResources.catalogHandle)
                let resolutionCandidate = await network.connectionCallLimiterResolution(for: connection.connectionID)
                let resolution = try XCTUnwrap(resolutionCandidate)
                let visibleWorkspace = await network.visibleWorkspaceUsed(
                    byConnection: connection.connectionID,
                    windowID: window.windowID,
                    hasTabHint: false
                )
                let identityCandidate = await network.captureWindowToolDispatchIdentity(
                    windowID: window.windowID,
                    catalogRegistrationHandle: handle,
                    workspaceID: visibleWorkspace
                )
                let identity = try XCTUnwrap(identityCandidate)
                let authorization = await network.toolDispatchAuthorization(
                    connectionID: connection.connectionID,
                    resolution: resolution,
                    windowIdentity: identity,
                    policyAdmissionToken: nil
                )
                let invocationID = UUID()
                return ToolInvocationContext(
                    origin: .network,
                    invocationID: invocationID,
                    requestID: nil,
                    toolName: MCPWindowToolName.workspaceContext,
                    metadata: MCPRequestMetadata(
                        connectionID: connection.connectionID,
                        clientName: "BindContextRoutingAuthorityTests",
                        windowID: window.windowID,
                        invocationID: invocationID
                    ),
                    dispatchAuthorization: authorization
                )
            }

            let closingContext = try await makeContext(for: closing)
            let stayingContext = try await makeContext(for: staying)
            let closingBefore = await network.validateToolInvocationContext(
                closingContext,
                expectedWindowID: closing.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(closing.mcpServer)
            )
            let stayingBefore = await network.validateToolInvocationContext(
                stayingContext,
                expectedWindowID: staying.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(staying.mcpServer)
            )
            XCTAssertTrue(closingBefore)
            XCTAssertTrue(stayingBefore)

            closing.beginClose()

            let closingAfter = await network.validateToolInvocationContext(
                closingContext,
                expectedWindowID: closing.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(closing.mcpServer)
            )
            let stayingAfter = await network.validateToolInvocationContext(
                stayingContext,
                expectedWindowID: staying.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(staying.mcpServer)
            )
            XCTAssertFalse(closingAfter)
            XCTAssertTrue(stayingAfter)
        }

        @MainActor
        func testWindowChangingWorkspaceMidCallInvalidatesVisibleWorkspaceInvocation() async throws {
            let initialWorkspace = workspace(name: "Initial", root: "/tmp/repoprompt-initial-ws", contextID: UUID())
            let switchedWorkspace = workspace(name: "Switched", root: "/tmp/repoprompt-switched-ws", contextID: UUID())
            let target = try await makeWindow(activeWorkspace: initialWorkspace, savedWorkspaces: [switchedWorkspace])
            addTeardownBlock { @MainActor in
                _ = await target.mcpServer.setWindowToolsEnabled(false)
                await target.tearDown()
            }
            _ = installWindows([target])
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let enabled = await target.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)

            let network = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let handle = try XCTUnwrap(target.mcpServer.routeResources.catalogHandle)
            let resolutionCandidate = await network.connectionCallLimiterResolution(for: connection.connectionID)
            let resolution = try XCTUnwrap(resolutionCandidate)
            let visibleWorkspace = await network.visibleWorkspaceUsed(
                byConnection: connection.connectionID,
                windowID: target.windowID,
                hasTabHint: false
            )
            XCTAssertEqual(visibleWorkspace, initialWorkspace.id)
            let identityCandidate = await network.captureWindowToolDispatchIdentity(
                windowID: target.windowID,
                catalogRegistrationHandle: handle,
                workspaceID: visibleWorkspace
            )
            let identity = try XCTUnwrap(identityCandidate)
            let authorization = await network.toolDispatchAuthorization(
                connectionID: connection.connectionID,
                resolution: resolution,
                windowIdentity: identity,
                policyAdmissionToken: nil
            )
            let invocationID = UUID()
            let context = ToolInvocationContext(
                origin: .network,
                invocationID: invocationID,
                requestID: nil,
                toolName: MCPWindowToolName.workspaceContext,
                metadata: MCPRequestMetadata(
                    connectionID: connection.connectionID,
                    clientName: "BindContextRoutingAuthorityTests",
                    windowID: target.windowID,
                    invocationID: invocationID
                ),
                dispatchAuthorization: authorization
            )
            let validBeforeSwitch = await network.validateToolInvocationContext(
                context,
                expectedWindowID: target.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(target.mcpServer)
            )
            XCTAssertTrue(validBeforeSwitch)

            try await configureWindow(target, activeWorkspace: switchedWorkspace, savedWorkspaces: [initialWorkspace])
            let validAfterSwitch = await network.validateToolInvocationContext(
                context,
                expectedWindowID: target.windowID,
                expectedServerViewModelIdentity: ObjectIdentifier(target.mcpServer)
            )
            XCTAssertFalse(validAfterSwitch)
        }

        @MainActor
        func testWindowClosingJustBeforeMappingSaveRefusesAndSavesNothing() async throws {
            let closing = try await makeWindow(activeWorkspace: workspace(name: "Closing", root: "/tmp/repoprompt-closing-save", contextID: UUID()))
            addTeardownBlock { @MainActor in
                _ = await closing.mcpServer.setWindowToolsEnabled(false)
                await closing.tearDown()
            }
            _ = installWindows([closing])
            let enabled = await closing.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)

            let network = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let gate = RoutingBarrierGate()
            let closingID = closing.windowID
            let bindTask = Task {
                try await ServerNetworkManager.currentConnectionIDTaskLocal.withValue(connection.connectionID) {
                    try await network.withValidatedWindowBinding(
                        windowID: closingID,
                        connectionID: connection.connectionID,
                        validateBeforeSave: {
                            MCPRoutingInventory.shared.snapshot.window(withID: closingID)?.isClosing == false
                        }
                    ) {
                        await gate.enterAndWait()
                        return true
                    }
                }
            }
            await gate.waitUntilEntered()
            closing.beginClose()
            await gate.release()

            do {
                _ = try await bindTask.value
                XCTFail("A window closing just before mapping save must refuse and save nothing")
            } catch {}

            let selected = await network.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selected)
        }
    #endif

    #if DEBUG
        @MainActor
        func testMaterializedWindowBindingWithoutInvocationContextFailsClosedWithDiagnostic() async throws {
            let window = makeWindowInstance()
            addTeardownBlock { @MainActor in await window.tearDown() }
            let tools = await window.mcpServer.windowMCPTools
            let tool = try XCTUnwrap(tools.first { $0.name == "workspace_context" })
            let diagnostics = PR4InvocationDiagnosticRecorder()
            let executionCountBefore = window.mcpServer.test_activeToolExecutionCount()

            // Invoke the production materialized binding, not require() in isolation.
            // No network packet and no trusted-local scope may manufacture authority.
            await MCPInvocationContextBridge.currentTaskLocal.withValue(nil) {
                await MCPInvocationContextBridge.withDiagnosticSink({ diagnostics.record($0) }) {
                    do {
                        _ = try await tool(["op": .string("snapshot")])
                        XCTFail("An unscoped window binding must not enter its provider")
                    } catch {
                        XCTAssertEqual(error as? MCPInvocationContextFailure, .missingExpectedContext)
                    }
                }
            }
            XCTAssertEqual(diagnostics.snapshot(), [.missingExpectedContext])
            XCTAssertEqual(window.mcpServer.test_activeToolExecutionCount(), executionCountBefore)
        }

        private func toolText(_ result: (content: [MCP.Tool.Content], isError: Bool?)) -> String {
            result.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content { return text }
                return nil
            }.joined(separator: "\n")
        }
    #endif

    @MainActor
    private func makeWindowInstance() -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        return WindowState()
    }

    @MainActor
    private func configureWindow(
        _ window: WindowState,
        activeWorkspace: WorkspaceModel,
        savedWorkspaces: [WorkspaceModel] = []
    ) async throws {
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [activeWorkspace] + savedWorkspaces
        _ = await window.workspaceManager.switchWorkspace(
            to: activeWorkspace,
            saveState: false,
            reason: "bindContextRoutingAuthorityTest"
        )
        guard window.workspaceManager.activeWorkspaceID == activeWorkspace.id else {
            throw BindContextRoutingFixtureError.workspaceActivationFailed
        }
    }

    #if DEBUG
        private func makeProductionMCPConnection() async throws -> ProductionMCPConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer {
                for descriptor in descriptors where descriptor >= 0 {
                    Darwin.close(descriptor)
                }
            }

            let connectionID = UUID()
            let sessionToken = "bind-routing-\(UUID().uuidString)"
            let clientName = "BindContextRoutingAuthorityTests"
            let networkManager = ServerNetworkManager.shared
            let wasNetworkManagerRunning = await networkManager.isRunning()
            let connectionManager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                connectedFD: descriptors[0],
                parentManager: networkManager
            )
            descriptors[0] = -1
            let clientTransport = try UnixSocketMCPTransport(
                connectedFD: descriptors[1],
                connectionID: connectionID,
                correlationConnectionID: sessionToken
            )
            descriptors[1] = -1
            await networkManager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: connectionManager,
                pendingClientID: clientName
            )
            _ = await networkManager.debugInstallConnectionLimiterForTesting(connectionID: connectionID)

            do {
                try await connectionManager.start { $0.name == clientName }
                let client = Client(name: clientName, version: "1.0")
                _ = try await client.connect(transport: clientTransport)
                return ProductionMCPConnection(
                    client: client,
                    connectionID: connectionID,
                    connectionManager: connectionManager,
                    wasNetworkManagerRunning: wasNetworkManagerRunning
                )
            } catch {
                await clientTransport.disconnect()
                await connectionManager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                if !wasNetworkManagerRunning {
                    await networkManager.stop()
                }
                throw error
            }
        }
    #endif

    private func workspace(name: String, root: String, contextID: UUID) -> WorkspaceModel {
        WorkspaceModel(
            name: name,
            repoPaths: [root],
            composeTabs: [ComposeTabState(id: contextID, name: "Context")],
            activeComposeTabID: contextID
        )
    }

    @MainActor
    private func makeWindow(
        activeWorkspace: WorkspaceModel,
        savedWorkspaces: [WorkspaceModel] = []
    ) async throws -> WindowState {
        let window = makeWindowInstance()
        try await configureWindow(
            window,
            activeWorkspace: activeWorkspace,
            savedWorkspaces: savedWorkspaces
        )
        return window
    }

    @MainActor
    private func installWindows(_ windows: [WindowState]) -> WindowRoutingService {
        let previousWindows = WindowStatesManager.shared.allWindows
        WindowStatesManager.shared.allWindows = windows
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.allWindows = previousWindows
        }
        return WindowRoutingService(
            windowStates: WindowStatesManager.shared,
            networkMgr: ServerNetworkManager.shared
        )
    }
}

#if DEBUG
    private final class PR4InvocationDiagnosticRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [MCPInvocationContextFailure] = []

        func record(_ failure: MCPInvocationContextFailure) {
            lock.withLock { failures.append(failure) }
        }

        func snapshot() -> [MCPInvocationContextFailure] {
            lock.withLock { failures }
        }
    }

    private struct ProductionMCPConnection {
        let client: Client
        let connectionID: UUID
        let connectionManager: BootstrapSocketConnectionManager
        let wasNetworkManagerRunning: Bool

        func cleanup() async {
            let networkManager = ServerNetworkManager.shared
            await client.disconnect()
            await connectionManager.stop()
            await networkManager.debugRemoveConnection(connectionID)
            if !wasNetworkManagerRunning {
                await networkManager.stop()
            }
        }
    }
#endif

private enum BindContextRoutingFixtureError: Error {
    case workspaceActivationFailed
}

private actor RoutingBarrierGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enterWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}
