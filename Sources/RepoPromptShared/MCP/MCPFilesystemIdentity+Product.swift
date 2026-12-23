import Foundation

/// Product-owned names outside the MCP socket and discovery layout. Every switch is
/// exhaustive so that a new product must choose each value instead of inheriting CE's.
public extension MCPFilesystemIdentity {
    // MARK: - Derived identities

    /// The same product and protocol under another build flavor.
    func withBuildFlavor(_ buildFlavor: BuildFlavor) -> Self {
        Self(product: product, buildFlavor: buildFlavor, protocolVersion: protocolVersion)
    }

    /// The product whose stores a debug build may read but never write.
    var releaseCounterpart: Self {
        withBuildFlavor(.release)
    }

    /// Whether this identity's metadata must stay out of other profiles' roots.
    var isolatesState: Bool {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): true
        case (.repoPromptCE, .release): false
        }
    }

    // MARK: - Application and profile

    var productDisplayName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt CE"
        }
    }

    var preferencesDomain: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "com.repoprompt.ce.debug"
        case (.repoPromptCE, .release): "com.pvncher.repoprompt.ce"
        }
    }

    /// Release domains whose custom storage roots an isolated profile must avoid.
    var protectedPreferencesDomains: [String] {
        switch product {
        case .repoPromptCE: ["com.pvncher.repoprompt.ce", "com.repoprompt.ce", "dev.minibrain.agent"]
        }
    }

    /// The bundle a standalone helper asks Launch Services to open. CE release targets the
    /// distributed app's signed identifier, which differs from its preferences domain.
    var launchBundleIdentifier: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "com.repoprompt.ce.debug"
        case (.repoPromptCE, .release): "dev.minibrain.agent"
        }
    }

    /// Prompt storage relative to Application Support.
    var savedPromptsRelativePath: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "\(applicationStateDirectoryName)/SavedPrompts"
        case (.repoPromptCE, .release): "com.pvncher.repoprompt"
        }
    }

    var userDataBackupDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "RepoPrompt-Debug-Backup"
        case (.repoPromptCE, .release): "RepoPrompt-Backup"
        }
    }

    /// Device identity relative to Application Support.
    var deviceIdentityRelativePath: String {
        switch product {
        case .repoPromptCE: "com.repoprompt/device-id"
        }
    }

    var overseerProfileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "repoprompt-ce-debug-overseer-v1"
        case (.repoPromptCE, .release): "repoprompt-ce-release-overseer-v1"
        }
    }

    // MARK: - Debug profile seeding

    var debugSeedLockFileName: String {
        switch product {
        case .repoPromptCE: ".repoprompt-ce-debug-seed.lock"
        }
    }

    var debugRecoveryDirectoryName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt CE Debug Recovery"
        }
    }

    var oracleRetentionDirectoryPrefix: String {
        switch product {
        case .repoPromptCE: "rpce-oracle-retention-"
        }
    }

    // MARK: - Provider state

    /// Managed Codex state relative to Application Support.
    var codexStateRelativePath: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "RepoPrompt CE/Codex/Debug"
        case (.repoPromptCE, .release): "RepoPrompt CE/Codex/Release"
        }
    }

    var codexProjectionManifestFileName: String {
        switch product {
        case .repoPromptCE: ".repoprompt-agents-projection.json"
        }
    }

    // MARK: - MCP integration

    var mcpServerName: String {
        switch product {
        case .repoPromptCE: "RepoPromptCE"
        }
    }

    var grokRuntimeServerName: String {
        switch product {
        case .repoPromptCE: "RepoPromptCEGrokRuntime"
        }
    }

    var mcpToolNamespace: String {
        "mcp__\(mcpServerName)"
    }

    var cursorInstallName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt"
        }
    }

    /// The CLI announces itself with this prefix and the app admits its verified helper by it.
    var cliClientNamePrefix: String {
        switch product {
        case .repoPromptCE: "RepoPrompt CLI"
        }
    }

    /// Names the generated Claude wrapper in its ownership marker and diagnostics.
    var claudeWrapperLabel: String {
        switch product {
        case .repoPromptCE: "claude-rpce"
        }
    }

    var claudeWrapperTemporaryPrefix: String {
        switch product {
        case .repoPromptCE: "claude-rp-"
        }
    }

    /// The command named in generated guidance. CE documents its release command in both flavors.
    var documentedCLICommandName: String {
        switch product {
        case .repoPromptCE: releaseCounterpart.pathCLICommandName
        }
    }

    /// Leads generated skill and slash-command names.
    var workflowCommandPrefix: String {
        switch product {
        case .repoPromptCE: "rp-"
        }
    }

    /// Leads the frontmatter keys that mark a generated skill as this product's to update or remove.
    var managedSkillKeyPrefix: String {
        switch product {
        case .repoPromptCE: "repoprompt_"
        }
    }

    /// Leads the OpenCode mode identifiers this product provides to the runs it launches.
    var openCodeModePrefix: String {
        switch product {
        case .repoPromptCE: "repoprompt_"
        }
    }

    /// Commands earlier releases wrote into the user's OpenCode config and may now remove.
    var legacyOpenCodeCommandNames: Set<String> {
        switch product {
        case .repoPromptCE: ["repoprompt_cli", "repoprompt_cli_debug", "repoprompt-mcp"]
        }
    }

    /// Lowercased install directories that mark a longer command path as one of those commands.
    var legacyOpenCodeInstallDirectories: [String] {
        switch product {
        case .repoPromptCE: ["/repoprompt/"]
        }
    }

    /// Leads reusable provider working directories under the temporary directory.
    var providerScratchDirectoryPrefix: String {
        switch product {
        case .repoPromptCE: "RepoPrompt"
        }
    }

    var discoveryScratchDirectoryName: String {
        "\(providerScratchDirectoryPrefix)Discover"
    }

    var headlessChildDirectoryPrefix: String {
        switch product {
        case .repoPromptCE: "rpce-h-"
        }
    }

    var headlessReadSlotDirectoryName: String {
        switch product {
        case .repoPromptCE: "repoprompt-ce-headless-file-reads"
        }
    }

    var socketOwnershipRecordPrefix: String {
        switch product {
        case .repoPromptCE: "repoprompt-ce-socket-identity-v1"
        }
    }

    // MARK: - System routing

    var urlScheme: String {
        switch product {
        case .repoPromptCE: "repoprompt-ce"
        }
    }

    /// Schemes accepted for links created by earlier releases, never generated.
    var legacyURLSchemes: [String] {
        switch product {
        case .repoPromptCE: ["repoprompt"]
        }
    }

    var spotlightItemPrefix: String {
        switch product {
        case .repoPromptCE: "rpce.spotlight.v1."
        }
    }

    // MARK: - Git

    var worktreeContainerDirectoryName: String {
        switch product {
        case .repoPromptCE: ".repoprompt-worktrees"
        }
    }

    /// Leads generated worktree directories (`rp-agent-…`) and branches (`rp/agent/…`).
    var worktreeNamePrefix: String {
        switch product {
        case .repoPromptCE: "rp"
        }
    }

    var worktreeMutexDirectoryName: String {
        switch product {
        case .repoPromptCE: "repoprompt-mutex"
        }
    }
}
