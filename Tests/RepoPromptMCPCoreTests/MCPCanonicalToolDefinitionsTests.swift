import Foundation
import MCP
import RepoPromptDomainRuntime
@testable import RepoPromptMCPCore
import RepoPromptShared
import RepoPromptTestSupport
import XCTest

final class MCPCanonicalToolDefinitionsTests: XCTestCase {
    func testOverseerDescriptionsTeachBothModesWithoutRequiringRedundantCards() throws {
        // agent_session_link keeps its frozen, budgeted contract; the scope playbook lives on the
        // tools that request and exercise scopes.
        for name in [MCPWindowToolName.becomeOverseer, MCPWindowToolName.sessionAdmin, MCPWindowToolName.agentManage] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            XCTAssertTrue(definition.description.contains("Overseer full access"), name)
            XCTAssertTrue(definition.description.contains("ON"), name)
            XCTAssertTrue(definition.description.contains("OFF"), name)
            XCTAssertTrue(definition.description.contains("standing consent"), name)
        }
    }

    func testCanonicalGitAndWorktreeDescriptionsAdvertiseAppBackedDefaultRepositoryElection() throws {
        for name in [MCPWindowToolName.git, MCPWindowToolName.manageWorktree] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            for phrase in [
                "app-backed",
                "sole applicable worktree binding",
                "declared PRIMARY",
                "Multiple bindings require an explicit repository or identifying worktree selector",
                "relative to the default repository and do not choose one"
            ] {
                XCTAssertTrue(definition.description.contains(phrase), "\(name) lacks '\(phrase)':\n\(definition.description)")
            }
            let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
            let repoRoot = try XCTUnwrap(properties["repo_root"]?.objectValue?["description"]?.stringValue)
            XCTAssertTrue(repoRoot.contains("sole worktree binding"), "\(name) repo_root: \(repoRoot)")
            XCTAssertTrue(repoRoot.contains("declared PRIMARY"), "\(name) repo_root: \(repoRoot)")
            let encoded = try String(decoding: JSONEncoder().encode(definition), as: UTF8.self)
            XCTAssertFalse(encoded.localizedCaseInsensitiveContains("first loaded"), "\(name) still advertises a load-order default")
        }

        let git = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.git)).description
        XCTAssertTrue(git.contains("frozen selected repository target"), git)
        XCTAssertTrue(git.contains("inspects every loaded Git root"), git)
        let worktree = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.manageWorktree)).description
        XCTAssertTrue(worktree.contains("Merge ops use the session's bound source worktree"), worktree)
        XCTAssertTrue(worktree.contains("`all=true` removes bindings by identity"), worktree)
        XCTAssertTrue(worktree.contains("uses its first Git root"), worktree)
    }

    func testDefaultRepositoryElectionAdvertisementIsIdempotentAndScoped() throws {
        for name in [MCPWindowToolName.git, MCPWindowToolName.manageWorktree, MCPWindowToolName.agentRun] {
            let current = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            XCTAssertEqual(MCPDomainCanonicalToolDefinitions.test_advertiseDefaultRepositoryElection(current), current, name)
        }
        let worktree = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.manageWorktree))
        XCTAssertEqual(worktree.description.components(separatedBy: "**Default repository**").count, 2)
        let git = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.git))
        XCTAssertEqual(git.description.components(separatedBy: "- Default repository (app-backed)").count, 2)
        XCTAssertTrue(git.description.contains("log/show/blame run on the first listed repository only"), git.description)
        // A drifted anchor would append the replacement next to the stale sentence: exactly one copy remains.
        let agentRun = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentRun))
        XCTAssertEqual(agentRun.description.components(separatedBy: "Optional start-only worktree args").count, 2, agentRun.description)
    }

    func testCanonicalAgentRunDescriptionKeepsStartupPrimaryOnlyAndFullSetInheritance() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentRun))
        for phrase in [
            "App-backed starts bind only the declared PRIMARY workspace root",
            "a secondary root is refused",
            "selectors resolve only in PRIMARY's repository",
            "the `git`/`manage_worktree` default repository does not apply",
            "complete binding set, secondary roots included",
            "explicit worktree args take precedence, suppress parent inheritance"
        ] {
            XCTAssertTrue(definition.description.contains(phrase), "agent_run lacks '\(phrase)':\n\(definition.description)")
        }
        XCTAssertFalse(definition.description.contains("sole applicable worktree binding"), "startup must not advertise the generic default")
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        let repoRoot = try XCTUnwrap(properties["worktree_repo_root"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(repoRoot.contains("only the declared PRIMARY workspace root"), repoRoot)
        XCTAssertTrue(repoRoot.contains("a secondary root is refused"), repoRoot)
        let inherit = try XCTUnwrap(properties["inherit_worktree"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(inherit.contains("complete worktree binding set, secondary roots included"), inherit)
        for defaultDescription in [
            "New children of Agent Mode runs inherit their parent's worktree bindings by default",
            "App-backed starts in an occupied tab preserve that session's bindings by default"
        ] {
            XCTAssertTrue(definition.description.contains(defaultDescription), definition.description)
            XCTAssertTrue(inherit.contains(defaultDescription), inherit)
        }
        XCTAssertTrue(inherit.contains("suppress parent inheritance"), inherit)
        XCTAssertEqual(properties["inherit_worktree"]?.objectValue?["type"], .string("boolean"))
        XCTAssertEqual(properties["worktree_repo_root"]?.objectValue?["type"], .string("string"))
    }

    func testCanonicalSessionAdminDescriptionAdvertisesTargetSessionDefaultAndIdentityExceptions() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.sessionAdmin))
        for phrase in [
            "comes from the **target** session, never yours",
            "its sole worktree binding's checkout, or with no bindings its workspace's declared PRIMARY root",
            "With several bindings pass `repo_root` or an identifying `worktree`",
            "relative to that default and do not choose one",
            "A deferred bind picks its default when it applies, not when queued",
            "act by binding identity",
            "merge ops use the target's bound source and saved endpoints"
        ] {
            XCTAssertTrue(definition.description.contains(phrase), "session_admin lacks '\(phrase)':\n\(definition.description)")
        }
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        let repoRoot = try XCTUnwrap(properties["repo_root"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(repoRoot.contains("the target's sole worktree binding, or its declared PRIMARY root"), repoRoot)
        XCTAssertTrue(repoRoot.contains("merge_preview uses it only to choose among the target's bound sources"), repoRoot)
        let worktree = try XCTUnwrap(properties["worktree"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(worktree.contains("relative to the target's default repository"), worktree)
    }

    func testWorkspaceSwitchDocumentsOwnerRebindingForBothWindowModes() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "manage_workspaces"))
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        let flag = try XCTUnwrap(properties["open_in_new_window"]?.objectValue?["description"]?.stringValue)
        for text in [definition.description, flag] {
            XCTAssertTrue(text.contains("either value or omission"))
            XCTAssertTrue(text.contains("return another window_id and rebind to it"))
            XCTAssertTrue(text.contains("Headless rejects true"))
        }
        XCTAssertFalse(definition.description.contains("switch the target window to a workspace"))
    }

    func testCanonicalDefinitionsMatchReadableGeneratedReviewSnapshot() throws {
        let root = try RepoRoot.url()
        let snapshotURL = root.appendingPathComponent("docs/spec/mcp-domain-canonical-tool-definitions.generated.json")
        let updateMarker = root.appendingPathComponent(".build/update-mcp-domain-schema-review-snapshot")
        // The review file names RepoPrompt CE's worktree folder, the only text that differs between products.
        let ownFolder = MCPFilesystemIdentity.current.worktreeContainerDirectoryName
        let reviewFolder = MCPFilesystemIdentity.repoPromptCE(.release).worktreeContainerDirectoryName
        let definitions = try XCTUnwrap(String(data: MCPDomainCanonicalToolDefinitions.reviewSnapshotData(), encoding: .utf8))
        let generated = Data(definitions.replacingOccurrences(of: ownFolder, with: reviewFolder).utf8)
        if FileManager.default.fileExists(atPath: updateMarker.path) {
            try generated.write(to: snapshotURL, options: .atomic)
            try FileManager.default.removeItem(at: updateMarker)
        }
        XCTAssertEqual(try Data(contentsOf: snapshotURL), generated)
    }

    func testCanonicalAgentControlWaitDescriptionsUseConfiguredSubagentWaitPhrase() throws {
        let phrase = MCPTimeoutPolicy.configuredSubagentWaitDiscoveryPhrase
        for toolName in [MCPWindowToolName.agentRun, MCPWindowToolName.agentExplore] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            XCTAssertTrue(definition.description.contains(phrase), toolName)
            XCTAssertFalse(definition.description.localizedCaseInsensitiveContains("default 120"), toolName)
            XCTAssertFalse(definition.description.localizedCaseInsensitiveContains("default 300"), toolName)

            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let timeoutDescription = try XCTUnwrap(properties["timeout"]?.objectValue?["description"]?.stringValue)
            XCTAssertEqual(timeoutDescription, MCPTimeoutPolicy.agentControlTimeoutPropertyDescription)
        }

        let runDefinition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentRun))
        let runSchema = try XCTUnwrap(runDefinition.inputSchema.objectValue)
        let runProperties = try XCTUnwrap(runSchema["properties"]?.objectValue)
        let steerTimeoutDescription = try XCTUnwrap(runProperties["timeout_seconds"]?.objectValue?["description"]?.stringValue)
        XCTAssertEqual(steerTimeoutDescription, MCPTimeoutPolicy.agentControlSteerTimeoutPropertyDescription)
    }

    func testAgentRunRespondWaitExtendsTheClientDeadline() async {
        let session = InteractiveMCPClientSession(sessionToken: "test", clientName: "respond-wait-timeout")
        let extended = 600 + MCPTimeoutPolicy.agentLifecycleSetupAllowanceSeconds
            + MCPTimeoutPolicy.cliSemanticWaitResponseMarginSeconds
        let ordinary = MCPTimeoutPolicy.cliDefaultToolCallTimeoutSeconds
        let cases: [(String, [String: Value], TimeInterval)] = [
            ("explicit wait", ["wait": .bool(true), "timeout_seconds": .int(600)], extended),
            ("implied wait", ["timeout_seconds": .int(600)], extended),
            ("no wait", [:], ordinary),
            ("immediate", ["wait": .bool(true), "timeout_seconds": .int(0)], ordinary),
            ("wait=false", ["wait": .bool(false), "timeout_seconds": .int(600)], ordinary)
        ]
        for (label, waitArguments, expected) in cases {
            let timeout = await session.test_resolvedToolCallTimeout(
                toolName: "agent_run",
                arguments: waitArguments.merging(["op": .string("respond")]) { _, new in new }
            )
            XCTAssertEqual(timeout, expected, label)
        }
    }

    func testCanonicalizeAgentControlWaitSemanticsIsIdempotent() throws {
        for toolName in [MCPWindowToolName.agentRun, MCPWindowToolName.agentExplore] {
            let current = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            let once = MCPDomainCanonicalToolDefinitions.test_canonicalizeAgentControlWaitSemantics(current)
            let twice = MCPDomainCanonicalToolDefinitions.test_canonicalizeAgentControlWaitSemantics(once)
            XCTAssertEqual(once, twice, toolName)
        }
    }

    func testCanonicalAgentSchemasAdvertiseCursorModelParameterInputs() throws {
        for toolName in ["agent_run", "agent_manage"] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let parameters = try XCTUnwrap(properties["model_parameters"]?.objectValue, toolName)
            XCTAssertEqual(parameters["type"], .string("array"))
            let items = try XCTUnwrap(parameters["items"]?.objectValue)
            XCTAssertEqual(items["required"], .array([.string("config_id"), .string("value")]))
            let itemProperties = try XCTUnwrap(items["properties"]?.objectValue)
            XCTAssertEqual(itemProperties["config_id"]?.objectValue?["type"], .string("string"))
            XCTAssertEqual(itemProperties["value"]?.objectValue?["type"], .string("string"))
            XCTAssertTrue(definition.description.contains("model_parameters"), toolName)
        }
    }

    func testCanonicalAgentControlDescriptionsExplainCompoundTaskRoles() throws {
        let selectionClauses = [
            "app-backed sessions", "compound model_id", "assigns no task role to a fresh session",
            "set that role's default"
        ]
        let childClauses = [
            "agent_explore requires an engineer, pair, or design task role",
            "start a child that will need Explore helpers with one of those role labels"
        ]
        let resumeClauses = [
            "parented MCP sub-agents cannot use create_session or resume_session, whatever their role",
            "matching MCP control context keeps its task role even if model_id is supplied",
            "otherwise a role label installs that role", "an omitted or compound model_id installs none"
        ]
        let pointerClauses = [
            "effective workspace or global role defaults", "compound model_id",
            "assigns no task role", "see the tool description"
        ]
        var cases: [(label: String, text: String, required: [String])] = []
        for toolName in [MCPWindowToolName.agentRun, MCPWindowToolName.agentManage] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let modelDescription = try XCTUnwrap(properties["model_id"]?.objectValue?["description"]?.stringValue)
            let required = selectionClauses + childClauses
                + (toolName == MCPWindowToolName.agentManage ? resumeClauses : ["effective workspace or global role defaults"])
            let manageSelectionClauses = toolName == MCPWindowToolName.agentManage
                ? ["on create_session, a compound model_id pins the exact target"] : []
            let managePointerClauses = toolName == MCPWindowToolName.agentManage
                ? [
                    "on create_session, a compound model_id assigns no task role",
                    "on resume_session, a matching MCP control context keeps its task role even if model_id is supplied",
                    "otherwise an omitted or compound model_id installs none"
                ] : []
            cases.append(("\(toolName) description", definition.description, required + manageSelectionClauses))
            cases.append(("\(toolName).model_id", modelDescription, pointerClauses + managePointerClauses))
        }
        for entry in cases {
            let text = entry.text.replacingOccurrences(of: "`", with: "").lowercased()
            XCTAssertFalse(text.contains("role-default mapping"), entry.label)
            let missing = entry.required.filter { !text.contains($0.lowercased()) }
            XCTAssertTrue(
                missing.isEmpty,
                "\(entry.label) is missing compound task-role guidance: \(missing.joined(separator: "; "))"
            )
        }
    }

    func testCanonicalOracleSendToolsAdvertiseAttachmentsAndNotTheRetiredImages() throws {
        for toolName in OracleAttachmentContract.oracleToolNames {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            XCTAssertNil(properties[OracleAttachmentContract.legacyImagesArgumentName], toolName)
            let attachments = try XCTUnwrap(properties[OracleAttachmentContract.argumentName]?.objectValue, toolName)
            XCTAssertEqual(attachments["type"], .string("array"))
            XCTAssertEqual(attachments["maxItems"], .int(OracleAttachmentLimits.production.maxCount))
            let items = try XCTUnwrap(attachments["items"]?.objectValue)
            XCTAssertEqual(items["required"], .array([.string("path")]))
            let itemProperties = try XCTUnwrap(items["properties"]?.objectValue)
            XCTAssertEqual(itemProperties["path"]?.objectValue?["type"], .string("string"))
            XCTAssertEqual(itemProperties["title"]?.objectValue?["type"], .string("string"))
            XCTAssertEqual(
                itemProperties["title"]?.objectValue?["maxLength"],
                .int(OracleAttachmentLimits.production.maxTitleLength)
            )
        }
    }
}
