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
    private let home = URL(fileURLWithPath: "/Users/golden", isDirectory: true)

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
            (\.claudeWrapperCommandName, "claude-rpce", "claude-rpce-debug"),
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
        XCTAssertFalse(release.isolatesState)
        XCTAssertTrue(debug.isolatesState)
    }

    func testNamesSharedByBothFlavors() {
        let rows: [(name: KeyPath<MCPFilesystemIdentity, String>, value: String)] = [
            (\.applicationSupportDirectoryName, "RepoPrompt CE"),
            (\.socketDirectoryName, "repoprompt-ce-mcp"),
            (\.userSpaceCLIDirectoryName, "RepoPrompt"),
            (\.productDisplayName, "RepoPrompt CE"),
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
            (\.claudeWrapperLabel, "claude-rpce"),
            (\.claudeWrapperTemporaryPrefix, "claude-rp-"),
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

    /// The distributed Make Work app is signed as `dev.minibrain.agent` but keeps CE's runtime names.
    func testCurrentMakeWorkDistributionSharesReleaseNames() {
        XCTAssertEqual(release.launchBundleIdentifier, "dev.minibrain.agent")
        XCTAssertEqual(debug.launchBundleIdentifier, "com.repoprompt.ce.debug")
        XCTAssertEqual(
            debug.protectedPreferencesDomains,
            ["com.pvncher.repoprompt.ce", "com.repoprompt.ce", "dev.minibrain.agent"]
        )
        XCTAssertEqual(
            repoPromptLaunchArguments(executableURL: URL(fileURLWithPath: "/usr/local/bin/rpce-cli"), identity: release),
            ["-b", "dev.minibrain.agent"]
        )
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

    func testCustomMetadataIsUsedAsSelectedByReleaseAndNamespacedByDebug() throws {
        let selected = URL(fileURLWithPath: "/Volumes/Work/Custom", isDirectory: true)
        let releaseLocations = AppProfileLocations(identity: release, homeDirectory: home)
        let debugLocations = AppProfileLocations(identity: debug, homeDirectory: home, releaseCustomStorageRoots: [])
        XCTAssertEqual(releaseLocations.customWorkspaceDirectory(selectedDirectory: selected), selected)
        XCTAssertEqual(debugLocations.customWorkspaceDirectory(selectedDirectory: selected).path, "/Volumes/Work/Custom/RepoPrompt CE Debug")

        for (identity, state, custom) in [
            (release, "RepoPrompt CE", "/Volumes/Work/Custom"),
            (debug, "RepoPrompt CE Debug", "/Volumes/Work/Custom/RepoPrompt CE Debug")
        ] {
            let resolved = try DirectHeadlessRuntimeLocationResolver.resolve(
                environment: [:], currentDirectory: home, homeDirectory: home,
                temporaryDirectory: URL(fileURLWithPath: "/tmp/golden", isDirectory: true),
                customWorkspaceStoragePath: selected.path, identity: identity
            )
            XCTAssertEqual(resolved.workspaceStorageDirectory.path, custom)
            XCTAssertEqual(resolved.storageDirectory.path, "/Users/golden/Library/Application Support/\(state)", "Settings never follow the selection")
        }
    }

    func testGeneratedIntegrationsKeepPublishedNames() throws {
        XCTAssertEqual(
            try RepoPromptMCPServerConfiguration(command: "/bin/helper", args: ["--flag"]).prettyPrintedWrappedSettingsJSON(),
            """
            {
              "mcpServers" : {
                "RepoPromptCE" : {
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
            "rp-build", "rp-deep-plan", "rp-investigate", "rp-optimize", "rp-oracle-export",
            "rp-orchestrate", "rp-refactor", "rp-reminder", "rp-review"
        ])
        let skill = RepoPromptWorkflowPrompts.render(id: .reminder, variant: .cli)
        XCTAssertEqual(skill.split(separator: "\n").prefix(7).map(String.init), [
            "---", "name: \"rp-reminder\"", "description: \"Reminder to use rpce-cli\"", "repoprompt_managed: true",
            "repoprompt_skills_version: \(RepoPromptWorkflowPrompts.skillsVersion)", "repoprompt_variant: cli", "---"
        ])
        XCTAssertEqual(
            GitWorktreeDefaultPathPlanner.defaultContainer(forMainWorktreeRoot: URL(fileURLWithPath: "/src/app", isDirectory: true)).path,
            "/src/.repoprompt-worktrees/app"
        )
    }
}
