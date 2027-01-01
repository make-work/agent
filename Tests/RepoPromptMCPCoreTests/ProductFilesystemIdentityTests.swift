import Foundation
import RepoPromptDomainRuntime
@testable import RepoPromptMCPCore
import RepoPromptShared
import RepoPromptTestSandboxPreflight
import RepoPromptVCS
import XCTest

/// Literal expectations for every name a shipped product already wrote to disk, registered with the
/// system or published to another tool. Changing a row strands or misattributes existing user state.
final class ProductFilesystemIdentityTests: XCTestCase {
    private let release = MCPFilesystemIdentity.repoPromptCE(.release)
    private let debug = MCPFilesystemIdentity.repoPromptCE(.debug)
    private let minibrain = MCPFilesystemIdentity.minibrainAgent(.release)
    private let minibrainDebug = MCPFilesystemIdentity.minibrainAgent(.debug)
    private let home = URL(fileURLWithPath: "/Users/golden", isDirectory: true)

    func testEveryInstalledWorkflowRoutesCommandsAndPreservesItsInvocationPolicy() {
        let identity = MCPFilesystemIdentity.current
        for descriptor in WorkflowPromptCatalog.installDescriptors {
            for variant in [WorkflowPromptVariant.mcp, .cli] {
                let skill = RepoPromptWorkflowPrompts.render(id: descriptor.id, variant: variant)
                let body = RepoPromptWorkflowPrompts.stripYAMLFrontmatter(skill)
                XCTAssertTrue(skill.hasPrefix("---\nname: \"\(descriptor.name)\"\n"), descriptor.name)
                XCTAssertTrue(skill.contains("\(identity.managedSkillKeyPrefix)skills_version: \(RepoPromptWorkflowPrompts.skillsVersion)\n"))
                XCTAssertEqual(body.components(separatedBy: "$ARGUMENTS").count, descriptor.arguments.isEmpty ? 1 : 2, descriptor.name)
                XCTAssertEqual(body.contains("\(identity.documentedCLICommandName) -e 'windows'"), variant == .cli, descriptor.name)
                XCTAssertEqual(body.contains("bind_context"), variant == .mcp, descriptor.name)
                XCTAssertEqual(body.contains("--context-id"), variant == .cli, descriptor.name)
                XCTAssertFalse(body.contains("ask_oracle"), descriptor.name)
                let policy = RepoPromptWorkflowPrompts.codexSkillAgentPolicy(forSkillNamed: descriptor.name, variant: variant)
                XCTAssertEqual(policy.contains("allow_implicit_invocation: true"), descriptor.id == .reminder && variant == .mcp)
            }
        }
    }

    func testBuilderCopyCoreUsesTheSameBoundMCPInstructionsWithoutSkillMetadata() {
        let core = RepoPromptWorkflowPrompts.rpBuildCore
        let skill = RepoPromptWorkflowPrompts.render(id: .build, variant: .mcp)
        XCTAssertEqual(core.components(separatedBy: "bind_context").count, 2)
        XCTAssertTrue(core.contains("oracle_send"))
        XCTAssertFalse(core.contains("$ARGUMENTS"))
        XCTAssertTrue(skill.hasSuffix(core))
    }

    /// The compiled selection. Everything below it takes an explicit identity and proves nothing
    /// about which product a build contains.
    func testCurrentIsTheProductThisBuildWasCompiledFor() {
        #if MINIBRAIN_AGENT && DEBUG
            let (expected, command) = (minibrainDebug, "minibrain-agent-debug")
        #elseif MINIBRAIN_AGENT
            let (expected, command) = (minibrain, "minibrain-agent")
        #elseif DEBUG
            let (expected, command) = (debug, "rpce-cli-debug")
        #else
            let (expected, command) = (release, "rpce-cli")
        #endif
        XCTAssertEqual(MCPFilesystemIdentity.current, expected)
        XCTAssertEqual(MCPFilesystemIdentity.current.pathCLICommandName, command)
        XCTAssertEqual(AppProfileLocations.current.identity, expected)
    }

    func testFlavorSpecificNames() {
        let rows: [(name: KeyPath<MCPFilesystemIdentity, String>, release: String, debug: String)] = [
            (\.bootstrapSocketName, "repoprompt-ce-7.sock", "repoprompt-ce-D-7.sock"),
            (\.externalEventsDirectoryName, "MCPEvents-CE-7", "MCPEvents-CE-D-7"),
            (\.killSignalsDirectoryName, "MCPKillSignals-CE-7", "MCPKillSignals-CE-D-7"),
            (\.applicationStateDirectoryName, "RepoPrompt CE", "RepoPrompt CE Debug"),
            (\.stableWrapperConfigFileName, "discovery.json", "discovery_debug.json"),
            (\.networkConfigFileName, "mcp-config.json", "mcp-config_debug.json"),
            (\.routingStateFileName, "mcp-routing.json", "mcp-routing_debug.json"),
            (\.userSpaceCLIFileName, "repoprompt_ce_cli", "repoprompt_ce_cli_debug"),
            (\.pathCLICommandName, "rpce-cli", "rpce-cli-debug"),
            (\.preferencesDomain, "com.pvncher.repoprompt.ce", "com.repoprompt.ce.debug"),
            (\.savedPromptsRelativePath, "com.pvncher.repoprompt", "RepoPrompt CE Debug/SavedPrompts"),
            (\.userDataBackupDirectoryName, "RepoPrompt-Backup", "RepoPrompt-Debug-Backup"),
            (\.overseerProfileName, "repoprompt-ce-release-overseer-v1", "repoprompt-ce-debug-overseer-v1"),
            (\.codexStateRelativePath, "RepoPrompt CE/Codex/Release", "RepoPrompt CE/Codex/Debug")
        ]
        for row in rows {
            XCTAssertEqual(release[keyPath: row.name], row.release)
            XCTAssertEqual(debug[keyPath: row.name], row.debug)
        }
        XCTAssertEqual(release.claudeWrapperCommandName, "claude-rpce")
        XCTAssertEqual(debug.claudeWrapperCommandName, "claude-rpce-debug")
        XCTAssertEqual(release.claudeWrapperInstallPrefix, "claude-rp-")
        XCTAssertEqual(debug.claudeWrapperInstallPrefix, "claude-rp-")
        XCTAssertFalse(release.isolatesState)
        XCTAssertTrue(debug.isolatesState)
    }

    func testNamesSharedByBothFlavors() {
        let rows: [(name: KeyPath<MCPFilesystemIdentity, String>, value: String)] = [
            (\.applicationSupportDirectoryName, "RepoPrompt CE"),
            (\.bundledHelperExecutableName, "repoprompt-mcp"),
            (\.socketDirectoryName, "repoprompt-ce-mcp"),
            (\.userSpaceCLIDirectoryName, "RepoPrompt"),
            (\.productDisplayName, "RepoPrompt CE"),
            (\.menuDisplayName, "RepoPrompt"),
            (\.sentenceName, "RepoPrompt CE"),
            (\.deviceIdentityRelativePath, "com.repoprompt/device-id"),
            (\.debugSeedLockFileName, ".repoprompt-ce-debug-seed.lock"),
            (\.debugRecoveryDirectoryName, "RepoPrompt CE Debug Recovery"),
            (\.oracleRetentionDirectoryPrefix, "rpce-oracle-retention-"),
            (\.codexProjectionManifestFileName, ".repoprompt-agents-projection.json"),
            (\.mcpServerName, "RepoPromptCE"),
            (\.grokRuntimeServerName, "RepoPromptCEGrokRuntime"),
            (\.mcpToolNamespace, "mcp__RepoPromptCE"),
            (\.cursorInstallName, "RepoPrompt"),
            (\.cliClientNamePrefix, "RepoPrompt CLI"),
            (\.cliExecClientName, "RepoPrompt CLI (Exec)"),
            (\.documentedCLICommandName, "rpce-cli"),
            (\.workflowCommandPrefix, "rp-"),
            (\.managedSkillKeyPrefix, "repoprompt_"),
            (\.openCodeModePrefix, "repoprompt_"),
            (\.providerScratchDirectoryPrefix, "RepoPrompt"),
            (\.discoveryScratchDirectoryName, "RepoPromptDiscover"),
            (\.headlessChildDirectoryPrefix, "rpce-h-"),
            (\.headlessReadSlotDirectoryName, "repoprompt-ce-headless-file-reads"),
            (\.socketOwnershipRecordPrefix, "repoprompt-ce-socket-identity-v1"),
            (\.urlScheme, "repoprompt-ce"),
            (\.updateFeedURL, "https://raw.githubusercontent.com/make-work/agent-updates/main/stable/appcast.xml"),
            (\.spotlightItemPrefix, "rpce.spotlight.v1."),
            (\.worktreeContainerDirectoryName, ".repoprompt-worktrees"),
            (\.worktreeNamePrefix, "rp"),
            (\.worktreeMutexDirectoryName, "repoprompt-mutex")
        ]
        for identity in [release, debug] {
            for row in rows {
                XCTAssertEqual(identity[keyPath: row.name], row.value)
            }
            XCTAssertEqual(identity.legacyURLSchemes, ["repoprompt"])
            XCTAssertEqual(identity.legacyOpenCodeCommandNames, ["repoprompt_cli", "repoprompt_cli_debug", "repoprompt-mcp"])
            XCTAssertEqual(identity.legacyOpenCodeInstallDirectories, ["/repoprompt/"])
        }
    }

    /// RepoPrompt CE launches and protects only RepoPrompt CE.
    func testRepoPromptCENeverNamesAnotherProduct() {
        XCTAssertEqual(release.launchBundleIdentifier, "com.repoprompt.ce")
        XCTAssertEqual(debug.launchBundleIdentifier, "com.repoprompt.ce.debug")
        XCTAssertEqual(debug.protectedCustomStorageSelections.map(\.domain), ["com.pvncher.repoprompt.ce", "com.repoprompt.ce"])
        XCTAssertEqual(Set(debug.protectedCustomStorageSelections.map(\.key)), ["GlobalCustomStorageURL"])
        XCTAssertEqual(release.customStoragePreferenceKey, "GlobalCustomStorageURL")
        XCTAssertEqual(release.authorityPreferenceKey("agentModeAutoEditEnabled"), "agentModeAutoEditEnabled")
        for identity in [release, debug] {
            XCTAssertFalse(identity.grantsOverseerFullAccessByDefault)
            XCTAssertFalse(identity.allowsSelfWakeConfigurationByDefault)
            XCTAssertFalse(identity.enablesClaudeBashToolByDefault)
        }
        XCTAssertEqual(debug.protectedStateRelativePaths, ["RepoPrompt CE", "com.pvncher.repoprompt"])
        XCTAssertEqual(
            repoPromptLaunchArguments(executableURL: URL(fileURLWithPath: "/usr/local/bin/rpce-cli"), identity: release),
            ["-b", "com.repoprompt.ce"]
        )
    }

    func testMinibrainNames() {
        let rows: [(name: KeyPath<MCPFilesystemIdentity, String>, release: String, debug: String)] = [
            (\.productDisplayName, "minibrain Agent", "minibrain Agent Debug"),
            (\.menuDisplayName, "minibrain Agent", "minibrain Agent Debug"),
            (\.shortDisplayName, "Agent", "Agent"),
            (\.sentenceName, "Agent", "Agent"),
            (\.appBundleFileName, "Minibrain Agent.app", "Minibrain Agent Debug.app"),
            (\.preferencesDomain, "dev.minibrain.agent", "dev.minibrain.agent.debug"),
            (\.launchBundleIdentifier, "dev.minibrain.agent", "dev.minibrain.agent.debug"),
            (\.appExecutableName, "MinibrainAgent", "MinibrainAgentDebug"),
            (\.customStoragePreferenceKey, "MinibrainCustomStorageURL", "MinibrainCustomStorageURL"),
            (\.applicationSupportDirectoryName, "Minibrain Agent", "Minibrain Agent Debug"),
            (\.applicationStateDirectoryName, "Minibrain Agent", "Minibrain Agent Debug"),
            (\.savedPromptsRelativePath, "Minibrain Agent/SavedPrompts", "Minibrain Agent Debug/SavedPrompts"),
            (\.userDataBackupDirectoryName, "Minibrain-Agent-Backup", "Minibrain-Agent-Debug-Backup"),
            (\.deviceIdentityRelativePath, "Minibrain Agent/MCP/device-id", "Minibrain Agent Debug/MCP/device-id"),
            (\.overseerProfileName, "minibrain-agent-release-overseer-v1", "minibrain-agent-debug-overseer-v1"),
            (\.debugSeedLockFileName, ".minibrain-agent-profile.lock", ".minibrain-agent-debug-seed.lock"),
            (\.debugRecoveryDirectoryName, "Minibrain Agent Recovery", "Minibrain Agent Debug Recovery"),
            (\.oracleRetentionDirectoryPrefix, "mba-oracle-retention-", "mba-oracle-retention-"),
            (\.codexStateRelativePath, "Minibrain Agent/Codex", "Minibrain Agent Debug/Codex"),
            (\.codexProjectionManifestFileName, ".minibrain-agents-projection.json", ".minibrain-agents-projection.json"),
            (\.bundledHelperExecutableName, "minibrain-agent-mcp", "minibrain-agent-mcp"),
            (\.socketDirectoryName, "minibrain-agent-mcp", "minibrain-agent-mcp-d"),
            (\.bootstrapSocketName, "minibrain-agent-7.sock", "minibrain-agent-D-7.sock"),
            (\.socketOwnershipRecordPrefix, "minibrain-agent-socket-identity-v1", "minibrain-agent-debug-socket-identity-v1"),
            (\.externalEventsDirectoryName, "MCPEvents-MBA-7", "MCPEvents-MBA-D-7"),
            (\.killSignalsDirectoryName, "MCPKillSignals-MBA-7", "MCPKillSignals-MBA-D-7"),
            (\.networkConfigFileName, "mcp-config.json", "mcp-config_debug.json"),
            (\.routingStateFileName, "mcp-routing.json", "mcp-routing_debug.json"),
            (\.userSpaceCLIDirectoryName, ".minibrain/bin", ".minibrain-debug/bin"),
            (\.userSpaceCLIFileName, "minibrain-agent", "minibrain-agent-debug"),
            (\.pathCLICommandName, "minibrain-agent", "minibrain-agent-debug"),
            (\.documentedCLICommandName, "minibrain-agent", "minibrain-agent-debug"),
            (\.cliClientNamePrefix, "Minibrain Agent CLI", "Minibrain Agent Debug CLI"),
            (\.cliExecClientName, "Minibrain Agent CLI (Exec)", "Minibrain Agent Debug CLI (Exec)"),
            (\.mcpServerName, "MinibrainAgent", "MinibrainAgentDebug"),
            (\.grokRuntimeServerName, "MinibrainAgentGrokRuntime", "MinibrainAgentDebugGrokRuntime"),
            (\.mcpToolNamespace, "mcp__MinibrainAgent", "mcp__MinibrainAgentDebug"),
            (\.cursorInstallName, "MinibrainAgent", "MinibrainAgentDebug"),
            (\.workflowCommandPrefix, "mba-", "mba-debug-"),
            (\.managedSkillKeyPrefix, "minibrain_agent_", "minibrain_agent_debug_"),
            (\.openCodeModePrefix, "minibrain_agent_", "minibrain_agent_debug_"),
            (\.providerScratchDirectoryPrefix, "MinibrainAgent", "MinibrainAgentDebug"),
            (\.discoveryScratchDirectoryName, "Minibrain Agent/Discover", "Minibrain Agent Debug/Discover"),
            (\.headlessChildDirectoryPrefix, "mb-h-", "mbd-h-"),
            (\.headlessReadSlotDirectoryName, "minibrain-agent-headless-file-reads", "minibrain-agent-debug-headless-file-reads"),
            (\.urlScheme, "minibrain-agent", "minibrain-agent-debug"),
            (
                \.updateFeedURL,
                "https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml",
                "https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml"
            ),
            (\.spotlightItemPrefix, "mba-spotlight.v1.", "mba-debug-spotlight.v1."),
            (\.spotlightDomainSuffix, "b15.open-windows", "b15.open-windows"),
            (\.notificationIdentifierPrefix, "mba-b15.", "mba-debug-b15."),
            (\.fontScaleNotificationName, "dev.minibrain.agent.fontScaleDidChange", "dev.minibrain.agent.debug.fontScaleDidChange"),
            (\.logSubsystem, "dev.minibrain.agent", "dev.minibrain.agent.debug"),
            (\.worktreeContainerDirectoryName, ".minibrain-worktrees", ".minibrain-debug-worktrees"),
            (\.worktreeNamePrefix, "mba", "mba-debug"),
            (\.worktreeMutexDirectoryName, "minibrain-agent-mutex", "minibrain-agent-debug-mutex")
        ]
        for row in rows {
            XCTAssertEqual(minibrain[keyPath: row.name], row.release)
            XCTAssertEqual(minibrainDebug[keyPath: row.name], row.debug)
        }
        for identity in [minibrain, minibrainDebug] {
            XCTAssertNil(identity.claudeWrapperCommandName)
            XCTAssertNil(identity.claudeWrapperInstallPrefix)
            XCTAssertTrue(identity.isolatesState)
            XCTAssertTrue(identity.grantsOverseerFullAccessByDefault)
            XCTAssertTrue(identity.allowsSelfWakeConfigurationByDefault)
            XCTAssertTrue(identity.enablesClaudeBashToolByDefault)
            XCTAssertEqual(identity.authorityPreferenceKey("agentModeAutoEditEnabled"), "b15.agentModeAutoEditEnabled")
            // Minibrain answers no links, commands or configuration another product created.
            XCTAssertEqual(identity.legacyURLSchemes, [])
            XCTAssertEqual(identity.legacyOpenCodeCommandNames, [])
            XCTAssertEqual(identity.legacyOpenCodeInstallDirectories, [])
        }
    }

    func testAuthorityChoiceHonorsCurrentKeysAndOnlyLegacyOptOuts() throws {
        let suite = "ProductFilesystemIdentityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "testAuthorityChoice.\(UUID().uuidString)"
        let prefixed = minibrain.authorityPreferenceKey(key)
        func choice(_ identity: MCPFilesystemIdentity, fallback: Bool) -> Bool {
            identity.authorityChoice(key, in: defaults, default: fallback)
        }

        XCTAssertFalse(choice(release, fallback: false))
        XCTAssertTrue(choice(minibrain, fallback: true))

        defaults.set(true, forKey: key)
        XCTAssertTrue(choice(release, fallback: false), "CE stores its current choice under the plain key")
        XCTAssertFalse(choice(minibrain, fallback: false), "Legacy opt-in does not grant access")

        defaults.set(false, forKey: key)
        XCTAssertFalse(choice(release, fallback: true))
        XCTAssertFalse(choice(minibrain, fallback: true), "Legacy opt-out still counts")
        defaults.set(true, forKey: prefixed)
        XCTAssertTrue(choice(minibrain, fallback: false), "Current opt-in takes precedence over legacy opt-out")
        XCTAssertFalse(choice(release, fallback: true), "CE ignores Minibrain's key")

        defaults.set(true, forKey: key)
        defaults.set(false, forKey: prefixed)
        XCTAssertFalse(choice(minibrain, fallback: true), "Current opt-out takes precedence over legacy opt-in")
        defaults.set("0", forKey: prefixed)
        XCTAssertFalse(choice(minibrain, fallback: true), "A stored text opt-out is not unset")
        defaults.removeObject(forKey: prefixed)
        defaults.set("0", forKey: key)
        XCTAssertFalse(choice(release, fallback: true))
        XCTAssertFalse(choice(minibrain, fallback: true), "Legacy text opt-out still counts")
    }

    func testMinibrainProtectsEveryOtherProfile() {
        let shared = ["RepoPrompt CE", "RepoPrompt CE Debug", "RepoPrompt CE Debug Recovery", "com.pvncher.repoprompt", "com.repoprompt"]
        XCTAssertEqual(minibrain.protectedStateRelativePaths, shared + ["Minibrain Agent Debug", "Minibrain Agent Debug Recovery"])
        XCTAssertEqual(minibrainDebug.protectedStateRelativePaths, shared + ["Minibrain Agent", "Minibrain Agent Recovery"])
        func selections(_ identity: MCPFilesystemIdentity) -> [String] {
            identity.protectedCustomStorageSelections.map { "\($0.domain) \($0.key)" }
        }
        // Build 67 kept RepoPrompt CE's own selection in the domain Minibrain now uses.
        let foreign = ["com.pvncher.repoprompt.ce", "com.repoprompt.ce", "com.repoprompt.ce.debug", "dev.minibrain.agent"]
            .map { "\($0) GlobalCustomStorageURL" }
        XCTAssertEqual(selections(minibrain), foreign + ["dev.minibrain.agent.debug MinibrainCustomStorageURL"])
        XCTAssertEqual(selections(minibrainDebug), foreign + ["dev.minibrain.agent MinibrainCustomStorageURL"])
    }

    /// Builds up to 67 were signed as `dev.minibrain.agent` but ran as RepoPrompt CE release. That
    /// combination exists only in installed copies, and neither product may resolve to it again.
    func testNoProductKeepsTheEarlierMixedIdentity() {
        for identity in [release, debug, minibrain, minibrainDebug] {
            let isMinibrain = identity.launchBundleIdentifier.hasPrefix("dev.minibrain.agent")
            XCTAssertEqual(isMinibrain, identity.preferencesDomain.hasPrefix("dev.minibrain.agent"))
            XCTAssertEqual(isMinibrain, identity.applicationStateDirectoryName.hasPrefix("Minibrain Agent"))
            XCTAssertEqual(isMinibrain, identity.bootstrapSocketName.hasPrefix("minibrain-agent"))
        }
    }

    /// `sun_path` holds 104 bytes including the terminator. The longest user ID leaves room to spare,
    /// with `/private/tmp` as the resolved form.
    func testSocketPathsFitEveryUserID() {
        for (identity, count) in [(release, 54), (debug, 56), (minibrain, 58), (minibrainDebug, 62)] {
            let path = identity.bootstrapSocketURL(userID: .max).path
            XCTAssertEqual(path.utf8.count, count)
            XCTAssertLessThanOrEqual("/private\(path)".utf8.count, 103)
        }
        for (identity, count) in [(minibrain, 49), (minibrainDebug, 50)] {
            let path = "/tmp/\(identity.headlessChildDirectoryPrefix)\(uid_t.max)-01234567/c-0123456789AB.sock"
            XCTAssertEqual(path.utf8.count, count)
        }
    }

    func testDerivedIdentitiesKeepProductAndProtocol() {
        let future = MCPFilesystemIdentity(product: .repoPromptCE, buildFlavor: .debug, protocolVersion: 8)
        XCTAssertEqual(future.releaseCounterpart, MCPFilesystemIdentity(product: .repoPromptCE, buildFlavor: .release, protocolVersion: 8))
        XCTAssertEqual(future.releaseCounterpart.withBuildFlavor(.debug), future)
        XCTAssertEqual(future.bootstrapSocketName, "repoprompt-ce-D-8.sock")
        XCTAssertEqual(future.releaseCounterpart.externalEventsDirectoryName, "MCPEvents-CE-8")
        XCTAssertEqual(future.killSignalsDirectoryName, "MCPKillSignals-CE-D-8")
        XCTAssertEqual(future.applicationStateDirectoryName, "RepoPrompt CE Debug", "Only wire-facing names carry the protocol")
        XCTAssertEqual(MCPFilesystemIdentity.currentProtocolVersion, 7)
    }

    func testAppAndHelperResolveTheSameSocketAndInstallationFiles() {
        XCTAssertEqual(release.bootstrapSocketURL(userID: 501).path, "/tmp/repoprompt-ce-mcp-501/repoprompt-ce-7.sock")
        XCTAssertEqual(debug.bootstrapSocketURL(userID: 501).path, "/tmp/repoprompt-ce-mcp-501/repoprompt-ce-D-7.sock")
        XCTAssertEqual(MCPFilesystemConstants.bootstrapSocketURL(), MCPFilesystemIdentity.current.bootstrapSocketURL())
        XCTAssertEqual(MCPFilesystemConstants.eventsDirectoryURL(), MCPFilesystemIdentity.current.externalEventsDirectoryURL())
        for (identity, config) in [(release, "discovery.json"), (debug, "discovery_debug.json")] {
            XCTAssertEqual(
                Array(identity.stableWrapperConfigURL().pathComponents.suffix(5)),
                ["Library", "Application Support", "RepoPrompt CE", "MCP", config],
                "Installation files stay beside the release app's in both flavors"
            )
        }
    }

    func testStateAndPromptRootsFollowTheSuppliedHome() {
        let releaseLocations = AppProfileLocations(identity: release, homeDirectory: home)
        let debugLocations = AppProfileLocations(identity: debug, homeDirectory: home, releaseCustomStorageRoots: [])
        XCTAssertEqual(releaseLocations.workspaceRoot.path, "/Users/golden/Library/Application Support/RepoPrompt CE/Workspaces")
        XCTAssertEqual(debugLocations.workspaceRoot.path, "/Users/golden/Library/Application Support/RepoPrompt CE Debug/Workspaces")
        XCTAssertEqual(releaseLocations.savedPromptsRoot.path, "/Users/golden/Library/Application Support/com.pvncher.repoprompt")
        XCTAssertEqual(debugLocations.savedPromptsRoot.path, "/Users/golden/Library/Application Support/RepoPrompt CE Debug/SavedPrompts")
        XCTAssertEqual(debugLocations.releaseStateRoots, [releaseLocations.applicationSupportRoot, releaseLocations.savedPromptsRoot])
    }

    func testCustomMetadataIsUsedAsSelectedByReleaseAndNamespacedByDebug() {
        let selected = URL(fileURLWithPath: "/Volumes/Work/Custom", isDirectory: true)
        let releaseLocations = AppProfileLocations(identity: release, homeDirectory: home)
        let debugLocations = AppProfileLocations(identity: debug, homeDirectory: home, releaseCustomStorageRoots: [])
        XCTAssertEqual(releaseLocations.customWorkspaceDirectory(selectedDirectory: selected), selected)
        XCTAssertEqual(debugLocations.customWorkspaceDirectory(selectedDirectory: selected).path, "/Volumes/Work/Custom/RepoPrompt CE Debug")
    }

    func testGeneratedIntegrationsKeepPublishedNames() throws {
        let identity = MCPFilesystemIdentity.current
        XCTAssertEqual(
            try RepoPromptMCPServerConfiguration(command: "/bin/helper", args: ["--flag"]).prettyPrintedWrappedSettingsJSON(),
            """
            {
              "mcpServers" : {
                "\(identity.mcpServerName)" : {
                  "args" : [
                    "--flag"
                  ],
                  "command" : "/bin/helper"
                }
              }
            }
            """
        )
        XCTAssertEqual(RepoPromptWorkflowID.allCases.map(\.commandName).sorted(), [
            "build", "deep-plan", "investigate", "optimize", "oracle-export", "orchestrate", "refactor", "reminder", "review"
        ].map { identity.workflowCommandPrefix + $0 })
        let skill = RepoPromptWorkflowPrompts.render(id: .reminder, variant: .cli)
        let summary = WorkflowPromptCatalog.installDescriptors.first { $0.id == .reminder }?.description ?? ""
        XCTAssertEqual(skill.split(separator: "\n").prefix(7).map(String.init), [
            "---", "name: \"\(identity.workflowCommandPrefix)reminder\"",
            "description: \"\(summary) Uses \(identity.documentedCLICommandName).\"", "\(identity.managedSkillKeyPrefix)managed: true",
            "\(identity.managedSkillKeyPrefix)skills_version: \(RepoPromptWorkflowPrompts.skillsVersion)",
            "\(identity.managedSkillKeyPrefix)variant: cli", "---"
        ])
        XCTAssertTrue(skill.contains("`\(identity.documentedCLICommandName) -e 'windows'`"))
        XCTAssertEqual(
            GitWorktreeDefaultPathPlanner.defaultContainer(forMainWorktreeRoot: URL(fileURLWithPath: "/src/app", isDirectory: true)).path,
            "/src/\(identity.worktreeContainerDirectoryName)/app"
        )
    }

    func testAgentsMapConnectionRecordPathsAreDistinctAcrossAllFourProducts() {
        let paths = [release, debug, minibrain, minibrainDebug].map { identity in
            AgentsMapConnection.recordURL(
                in: AppProfileLocations(identity: identity, homeDirectory: home, releaseCustomStorageRoots: [])
            ).path
        }
        XCTAssertEqual(paths, [
            "/Users/golden/Library/Application Support/RepoPrompt CE/agentsMapConnection.json",
            "/Users/golden/Library/Application Support/RepoPrompt CE Debug/agentsMapConnection.json",
            "/Users/golden/Library/Application Support/Minibrain Agent/agentsMapConnection.json",
            "/Users/golden/Library/Application Support/Minibrain Agent Debug/agentsMapConnection.json"
        ])
        XCTAssertEqual(Set(paths).count, 4)
    }
}
