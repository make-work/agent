import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class GrokBuildPermissionAndIdentityTests: XCTestCase {
    // MARK: - Permission option policy

    func testEnableAlwaysApproveIsNeverAutoSelectableForGrok() {
        XCTAssertFalse(
            ACPPermissionOptionPolicy.isAutoSelectable(optionID: "enable-always-approve", for: .grokBuild)
        )
        XCTAssertTrue(ACPPermissionOptionPolicy.isAutoSelectable(optionID: "allow-once", for: .grokBuild))
        XCTAssertTrue(ACPPermissionOptionPolicy.isAutoSelectable(optionID: "allow-edits-session", for: .grokBuild))
    }

    func testOtherProvidersHaveNoDenylistedOptions() {
        XCTAssertTrue(ACPPermissionOptionPolicy.isAutoSelectable(optionID: "enable-always-approve", for: .cursor))
        XCTAssertTrue(ACPPermissionOptionPolicy.isAutoSelectable(optionID: "anything", for: .openCode))
    }

    func testDenylistMatchingNormalizesCaseAndWhitespace() {
        XCTAssertFalse(
            ACPPermissionOptionPolicy.isAutoSelectable(optionID: "  Enable-Always-Approve ", for: .grokBuild)
        )
    }

    // MARK: - MCP client identity

    func testMCPServerConfigurationKeepsAppDefaultAndExplicitCommand() throws {
        let defaulted = RepoPromptMCPServerConfiguration(name: "custom", args: ["arg"])
        XCTAssertEqual(defaulted.command, CLISymlinkManagerUserSpace.stableCLIPath)
        XCTAssertEqual(defaulted.name, "custom")
        XCTAssertEqual(defaulted.args, ["arg"])
        XCTAssertEqual(RepoPromptMCPServerConfiguration.repoPrompt.args, ["--backend", "app"])

        let explicit = RepoPromptMCPServerConfiguration(command: "/usr/bin/true", env: [.init(name: "FIRST", value: "1"), .init(name: "SECOND", value: "2")])
        XCTAssertNoThrow(try explicit.validateACPLaunchCommand())
        let entries = try XCTUnwrap(explicit.acpJSONObject["env"] as? [[String: String]])
        XCTAssertEqual(entries, [["name": "FIRST", "value": "1"], ["name": "SECOND", "value": "2"]])
        XCTAssertThrowsError(try RepoPromptMCPServerConfiguration(command: "").validateACPLaunchCommand()) { error in
            XCTAssertEqual(error as? RepoPromptMCPServerConfiguration.ACPCommandValidationError, .emptyCommand(serverName: RepoPromptMCPServerConfiguration.defaultServerName))
        }
    }

    func testGrokShellFamilyMatchesLiveObservedClientName() {
        // Frozen fixture: captured from grok 1.0.3 connecting to an ACP-injected MCP server
        // named "RepoPromptCE" on 2026-08-13.
        XCTAssertEqual(MCPClientIdentity.canonicalFamilyID("grok-shell-RepoPromptCE"), "grok-shell")
        XCTAssertTrue(MCPClientIdentity.matches("grok-shell-RepoPromptCE", AgentProviderKind.grokBuild.mcpClientNameHint))
    }

    func testRuntimeClientHintAndToolTitlesUseIsolatedServerName() {
        XCTAssertEqual(AgentProviderKind.grokBuild.mcpClientNameHint, "grok-shell-\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)")
        XCTAssertEqual(RepoPromptMCPServerConfiguration.repoPrompt.name, RepoPromptMCPServerConfiguration.defaultServerName, "Other providers keep the shared name")
        for tool in ["read_file", "ask_user"] {
            let qualified = "\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)__\(tool)"
            XCTAssertEqual(MCPIntegrationHelper.canonicalRepoPromptToolName(qualified), tool)
            XCTAssertEqual(
                ACPRuntimeEventParsing.normalizedToolName(from: ["title": qualified]),
                "mcp__\(RepoPromptMCPServerConfiguration.defaultServerName)__\(tool)"
            )
            XCTAssertEqual(
                MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: qualified, requestPayload: [:])?.normalizedToolName,
                tool
            )
            XCTAssertFalse(MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix("\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)Other__\(tool)"))
        }
    }

    func testPublicCatalogToolsHaveCanonicalRecognition() {
        var prefixes: [(value: String, explicit: Bool)] = [
            ("", false),
            ("functions.functions.", false)
        ]
        for server in [
            RepoPromptMCPServerConfiguration.defaultServerName,
            RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName
        ] {
            prefixes += [
                ("mcp__\(server)__", true),
                ("mcp_\(server)__", true),
                ("\(server)__", true),
                ("\(server)_", true),
                ("functions.functions.mcp__\(server)__", true)
            ]
        }

        // The public catalog is the oracle: new tools must not silently lose their identity.
        for tool in MCPDomainToolCatalog.orderedToolNames + ["ask_user_question"] {
            let canonical = tool == "ask_user_question" ? "ask_user" : tool
            for prefix in prefixes {
                let name = prefix.value + tool
                XCTAssertEqual(MCPIntegrationHelper.canonicalRepoPromptToolName(name), canonical, name)
                XCTAssertEqual(MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(name), prefix.explicit, name)
            }
        }

        for name in [
            "agent_self",
            "mcp__\(RepoPromptMCPServerConfiguration.defaultServerName)__agent_self",
            "functions.functions.\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)__agent_self",
            "not_a_public_tool",
            "\(RepoPromptMCPServerConfiguration.defaultServerName)__not_a_public_tool",
            "mcp__OtherServer__manage_worktree",
            "\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)Other__self_compact"
        ] {
            XCTAssertNil(MCPIntegrationHelper.canonicalRepoPromptToolName(name), name)
            XCTAssertFalse(MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(name), name)
        }
    }

    func testGrokShellFamilyRequiresSeparatorBoundary() {
        XCTAssertNil(MCPClientIdentity.canonicalFamilyID("grok-shellx"))
        XCTAssertNil(MCPClientIdentity.canonicalFamilyID("grok-shel"))
        XCTAssertEqual(MCPClientIdentity.canonicalFamilyID("grok-shell"), "grok-shell")
    }

    // MARK: - Controller reuse key

    func testGrokControllerReuseKeysOnPermissionAndModel() async throws {
        let workspace = try makeTestDirectory(name: "GrokBuildReuseKeyTests")
        func makeController(autoApprove: Bool, model: String?) throws -> ACPAgentSessionController {
            try ACPAgentSessionController(
                provider: ReuseKeyFakeGrokProvider(),
                runRequest: ACPRunRequest(
                    agentKind: .grokBuild,
                    modelString: model,
                    workspacePath: workspace.path,
                    resumeSessionID: nil,
                    attachments: [],
                    taskLabelKind: nil,
                    autoApproveAllToolPermissions: autoApprove
                )
            )
        }
        func request(autoApprove: Bool, model: String?) -> ACPRunRequest {
            ACPRunRequest(
                agentKind: .grokBuild,
                modelString: model,
                workspacePath: workspace.path,
                resumeSessionID: nil,
                attachments: [],
                taskLabelKind: nil,
                autoApproveAllToolPermissions: autoApprove
            )
        }

        let managed = try makeController(autoApprove: false, model: nil)
        let managedCompatible = await managed.isCompatibleWith(request: request(autoApprove: false, model: nil))
        let managedPermissionMismatch = await managed.isCompatibleWith(request: request(autoApprove: true, model: nil))
        let managedModelMismatch = await managed.isCompatibleWith(request: request(autoApprove: false, model: "grok-4.5"))
        XCTAssertTrue(managedCompatible)
        XCTAssertFalse(managedPermissionMismatch, "permission change must force a fresh Grok process")
        XCTAssertFalse(managedModelMismatch, "concrete→default/model change must force a fresh Grok process")

        let explicit = try makeController(autoApprove: false, model: "grok-4.5")
        let explicitSame = await explicit.isCompatibleWith(request: request(autoApprove: false, model: "grok-4.5"))
        let explicitCaseVariant = await explicit.isCompatibleWith(request: request(autoApprove: false, model: "GROK-4.5"))
        XCTAssertTrue(explicitSame)
        XCTAssertTrue(explicitCaseVariant, "normalized model raw comparison is case-insensitive")

        await managed.shutdown()
        await explicit.shutdown()
    }

    func testProcessIsReusedOnlyWithTheKeyItWasStartedWith() async throws {
        let workspace = try makeTestDirectory(name: "GrokBuildKeyTests")
        let cases: [(launched: String?, stored: String?, reused: Bool)] = [
            ("fixture-value", " fixture-value\n", true),
            ("fixture-value", "changed-value", false),
            ("fixture-value", nil, false),
            (nil, "fixture-value", false),
            (nil, " ", true)
        ]
        for (launched, stored, reused) in cases {
            let controller = try ACPAgentSessionController(
                provider: ReuseKeyFakeGrokProvider(launchKey: launched),
                runRequest: ACPRunRequest(
                    agentKind: .grokBuild,
                    modelString: nil,
                    workspacePath: workspace.path,
                    resumeSessionID: nil,
                    attachments: [],
                    taskLabelKind: nil,
                    autoApproveAllToolPermissions: false
                )
            )
            let matches = await controller.startedWithGrokKey(stored)
            XCTAssertEqual(matches, reused, "launched \(launched ?? "without a key"), stored \(stored ?? "none")")
            await controller.shutdown()
        }
    }
}

/// Minimal Grok provider double for controller-lifecycle tests (no launch resolution).
private struct ReuseKeyFakeGrokProvider: ACPAgentProvider {
    var launchKey: String?

    var providerID: ACPProviderID {
        .grokBuild
    }

    func support(for _: ACPRunRequest) async -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        ACPLaunchConfiguration(
            providerID: providerID,
            command: "/bin/echo",
            arguments: [],
            environment: launchKey.map { ["XAI_API_KEY": $0] } ?? [:],
            workingDirectory: request.workspacePath,
            additionalPathHints: [],
            enableDebugLogging: false
        )
    }

    func makeSessionConfiguration(
        for request: ACPRunRequest,
        mcpServer _: RepoPromptMCPServerConfiguration
    ) throws -> ACPSessionConfiguration {
        try ACPSessionConfiguration(
            mode: .new,
            workingDirectory: request.workspacePath ?? FileManager.default.temporaryDirectory.path,
            mcpServers: []
        )
    }

    func buildPromptBlocks(for message: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        [["type": "text", "text": message.userMessage]]
    }

    func normalizeSessionUpdate(_: [String: Any], sessionID _: String) -> [NormalizedAgentRuntimeEvent] {
        []
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }
}
