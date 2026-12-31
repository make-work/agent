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
        case (.minibrainAgent, _): true
        }
    }

    // MARK: - Application and profile

    var productDisplayName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "RepoPrompt CE"
        case (.minibrainAgent, .release): "minibrain Agent"
        case (.minibrainAgent, .debug): "minibrain Agent Debug"
        }
    }

    /// The installed file keeps the capitalization of its Application Support folder.
    var appBundleFileName: String {
        "\(applicationSupportDirectoryName).app"
    }

    var shortDisplayName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt"
        case .minibrainAgent: "Agent"
        }
    }

    var menuDisplayName: String {
        switch product {
        case .repoPromptCE: shortDisplayName
        case .minibrainAgent: productDisplayName
        }
    }

    var sentenceName: String {
        switch product {
        case .repoPromptCE: productDisplayName
        case .minibrainAgent: shortDisplayName
        }
    }

    var preferencesDomain: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "com.repoprompt.ce.debug"
        case (.repoPromptCE, .release): "com.pvncher.repoprompt.ce"
        case (.minibrainAgent, .debug): "dev.minibrain.agent.debug"
        case (.minibrainAgent, .release): "dev.minibrain.agent"
        }
    }

    /// This product's preferences as both the app and its helper see them. A helper started through
    /// a link has no bundle identity, so it opens the domain by name. Inside the app's bundle that
    /// name is refused because it already is the standard domain.
    var preferences: UserDefaults {
        let own: UserDefaults? = switch product {
        case .repoPromptCE: nil
        case .minibrainAgent: UserDefaults(suiteName: preferencesDomain)
        }
        return own ?? .standard
    }

    /// Preference domains and keys that may name another profile's custom storage root. Minibrain
    /// lists its own release domain: a Make Work build of RepoPrompt CE stored a selection there.
    var protectedCustomStorageSelections: [(domain: String, key: String)] {
        let ce = Self.repoPromptCE(.release)
        let release = ce.customStoragePreferenceKey
        let domains = [ce.preferencesDomain, ce.launchBundleIdentifier].map { (domain: $0, key: release) }
        switch product {
        case .repoPromptCE: return domains
        case .minibrainAgent:
            let otherFlavor = withBuildFlavor(buildFlavor == .debug ? .release : .debug)
            return domains + [
                (Self.repoPromptCE(.debug).preferencesDomain, release),
                (withBuildFlavor(.release).preferencesDomain, release),
                (otherFlavor.preferencesDomain, otherFlavor.customStoragePreferenceKey)
            ]
        }
    }

    /// Where this product keeps the custom storage selection within its own domain.
    var customStoragePreferenceKey: String {
        switch product {
        case .repoPromptCE: "GlobalCustomStorageURL"
        case .minibrainAgent: "MinibrainCustomStorageURL"
        }
    }

    /// Leads preferences that grant access or start work unattended.
    static let authorityPreferencePrefix = "b15."

    /// The stored key for a preference that grants access or starts work unattended. Make Work builds
    /// of RepoPrompt CE saved such choices in the domain Minibrain now uses. Minibrain keeps
    /// new choices separate and never modifies the old keys.
    func authorityPreferenceKey(_ key: String) -> String {
        switch product {
        case .repoPromptCE: key
        case .minibrainAgent: Self.authorityPreferencePrefix + key
        }
    }

    /// The user's choice for a setting that grants access, or `fallback` if there is none. Builds up to 67
    /// saved choices under plain keys. Minibrain honors an old opt-out, but not an old opt-in.
    func authorityChoice(_ key: String, in defaults: UserDefaults, default fallback: Bool) -> Bool {
        let stored = authorityPreferenceKey(key)
        if defaults.object(forKey: stored) != nil { return defaults.bool(forKey: stored) }
        if defaults.object(forKey: key) != nil, !defaults.bool(forKey: key) { return false }
        return fallback
    }

    /// Whether an Overseer has full access until the user chooses otherwise.
    var grantsOverseerFullAccessByDefault: Bool {
        switch product {
        case .repoPromptCE: false
        case .minibrainAgent: true
        }
    }

    /// Whether agents may change their own wake settings until the user chooses otherwise.
    var allowsSelfWakeConfigurationByDefault: Bool {
        switch product {
        case .repoPromptCE: false
        case .minibrainAgent: true
        }
    }

    /// Whether Claude's Bash tool is available until the user chooses otherwise. Approvals still apply.
    var enablesClaudeBashToolByDefault: Bool {
        switch product {
        case .repoPromptCE: false
        case .minibrainAgent: true
        }
    }

    /// Whether a saved chat's Auto Edit may be off because an importer wrote that, not the user.
    var mayHaveImportedAutoEditOff: Bool {
        switch product {
        case .repoPromptCE: false
        case .minibrainAgent: true
        }
    }

    /// State, relative to Application Support, that this profile may never open or contain.
    var protectedStateRelativePaths: [String] {
        switch product {
        case .repoPromptCE:
            return [releaseCounterpart.applicationStateDirectoryName, releaseCounterpart.savedPromptsRelativePath]
        case .minibrainAgent:
            let (release, debug) = (Self.repoPromptCE(.release), Self.repoPromptCE(.debug))
            let otherFlavor = withBuildFlavor(buildFlavor == .debug ? .release : .debug)
            return [
                release.applicationStateDirectoryName, debug.applicationStateDirectoryName, debug.debugRecoveryDirectoryName,
                release.savedPromptsRelativePath, (release.deviceIdentityRelativePath as NSString).deletingLastPathComponent,
                otherFlavor.applicationStateDirectoryName, otherFlavor.debugRecoveryDirectoryName
            ]
        }
    }

    /// Managed commands keep this entry point across upgrades and restores to Build 88.
    var helperLinkName: String {
        switch product {
        case .repoPromptCE: bundledHelperExecutableName
        case .minibrainAgent: "repoprompt-mcp"
        }
    }

    var bundledHelperExecutableName: String {
        switch product {
        case .repoPromptCE: "repoprompt-mcp"
        case .minibrainAgent: "minibrain-agent-mcp"
        }
    }

    /// The main executable inside this product's app bundle.
    var appExecutableName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "RepoPromptDebug"
        case (.repoPromptCE, .release): "RepoPrompt"
        case (.minibrainAgent, .debug): "MinibrainAgentDebug"
        case (.minibrainAgent, .release): "MinibrainAgent"
        }
    }

    /// The bundle a standalone helper asks Launch Services to open.
    var launchBundleIdentifier: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "com.repoprompt.ce.debug"
        case (.repoPromptCE, .release): "com.repoprompt.ce"
        case (.minibrainAgent, _): preferencesDomain
        }
    }

    /// Prompt storage relative to Application Support.
    var savedPromptsRelativePath: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "\(applicationStateDirectoryName)/SavedPrompts"
        case (.repoPromptCE, .release): "com.pvncher.repoprompt"
        case (.minibrainAgent, _): "\(applicationStateDirectoryName)/SavedPrompts"
        }
    }

    var userDataBackupDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "RepoPrompt-Debug-Backup"
        case (.repoPromptCE, .release): "RepoPrompt-Backup"
        case (.minibrainAgent, .debug): "Minibrain-Agent-Debug-Backup"
        case (.minibrainAgent, .release): "Minibrain-Agent-Backup"
        }
    }

    /// Device identity relative to Application Support.
    var deviceIdentityRelativePath: String {
        switch product {
        case .repoPromptCE: "com.repoprompt/device-id"
        case .minibrainAgent: "\(applicationStateDirectoryName)/MCP/device-id"
        }
    }

    var overseerProfileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "repoprompt-ce-debug-overseer-v1"
        case (.repoPromptCE, .release): "repoprompt-ce-release-overseer-v1"
        case (.minibrainAgent, .debug): "minibrain-agent-debug-overseer-v1"
        case (.minibrainAgent, .release): "minibrain-agent-release-overseer-v1"
        }
    }

    // MARK: - Profile admission

    /// Beside the state directory, so that publishing or replacing the directory never moves the lock.
    var debugSeedLockFileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): ".repoprompt-ce-debug-seed.lock"
        case (.minibrainAgent, .debug): ".minibrain-agent-debug-seed.lock"
        case (.minibrainAgent, .release): ".minibrain-agent-profile.lock"
        }
    }

    /// Beside the state directory. Holds archived debug profiles and unpublished first-run stages.
    var debugRecoveryDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "RepoPrompt CE Debug Recovery"
        case (.minibrainAgent, .debug): "Minibrain Agent Debug Recovery"
        case (.minibrainAgent, .release): "Minibrain Agent Recovery"
        }
    }

    var oracleRetentionDirectoryPrefix: String {
        switch product {
        case .repoPromptCE: "rpce-oracle-retention-"
        case .minibrainAgent: "mba-oracle-retention-"
        }
    }

    // MARK: - Provider state

    /// Managed Codex state relative to Application Support.
    var codexStateRelativePath: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug): "RepoPrompt CE/Codex/Debug"
        case (.repoPromptCE, .release): "RepoPrompt CE/Codex/Release"
        case (.minibrainAgent, _): "\(applicationStateDirectoryName)/Codex"
        }
    }

    var codexProjectionManifestFileName: String {
        switch product {
        case .repoPromptCE: ".repoprompt-agents-projection.json"
        case .minibrainAgent: ".minibrain-agents-projection.json"
        }
    }

    // MARK: - MCP integration

    var mcpServerName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "RepoPromptCE"
        case (.minibrainAgent, .debug): "MinibrainAgentDebug"
        case (.minibrainAgent, .release): "MinibrainAgent"
        }
    }

    var grokRuntimeServerName: String {
        switch product {
        case .repoPromptCE: "RepoPromptCEGrokRuntime"
        case .minibrainAgent: "\(mcpServerName)GrokRuntime"
        }
    }

    var mcpToolNamespace: String {
        "mcp__\(mcpServerName)"
    }

    var cursorInstallName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt"
        case .minibrainAgent: mcpServerName
        }
    }

    /// The CLI announces itself with this prefix and the app admits its verified helper by it.
    var cliClientNamePrefix: String {
        switch product {
        case .repoPromptCE: "RepoPrompt CLI"
        case .minibrainAgent: "\(applicationStateDirectoryName) CLI"
        }
    }

    /// The name of one-off `exec` commands. The app recognizes them by it, so both sides use this value.
    var cliExecClientName: String {
        "\(cliClientNamePrefix) (Exec)"
    }

    /// Only products that offer installation stage a wrapper script.
    var claudeWrapperInstallPrefix: String? {
        switch product {
        case .repoPromptCE: "claude-rp-"
        case .minibrainAgent: nil
        }
    }

    /// The command named in generated guidance. CE documents its release command in both flavors.
    var documentedCLICommandName: String {
        switch product {
        case .repoPromptCE: releaseCounterpart.pathCLICommandName
        case .minibrainAgent: pathCLICommandName
        }
    }

    /// Leads generated skill and slash-command names.
    var workflowCommandPrefix: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "rp-"
        case (.minibrainAgent, .debug): "mba-debug-"
        case (.minibrainAgent, .release): "mba-"
        }
    }

    /// Leads the frontmatter keys that mark a generated skill as this product's to update or remove.
    var managedSkillKeyPrefix: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "repoprompt_"
        case (.minibrainAgent, .debug): "minibrain_agent_debug_"
        case (.minibrainAgent, .release): "minibrain_agent_"
        }
    }

    /// Leads the OpenCode mode identifiers this product provides to the runs it launches.
    var openCodeModePrefix: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "repoprompt_"
        case (.minibrainAgent, .debug): "minibrain_agent_debug_"
        case (.minibrainAgent, .release): "minibrain_agent_"
        }
    }

    /// Commands earlier releases wrote into the user's OpenCode config and may now remove.
    var legacyOpenCodeCommandNames: Set<String> {
        switch product {
        case .repoPromptCE: ["repoprompt_cli", "repoprompt_cli_debug", "repoprompt-mcp"]
        case .minibrainAgent: []
        }
    }

    /// Lowercased install directories that mark a longer command path as one of those commands.
    var legacyOpenCodeInstallDirectories: [String] {
        switch product {
        case .repoPromptCE: ["/repoprompt/"]
        case .minibrainAgent: []
        }
    }

    /// Leads reusable provider working directories under the temporary directory.
    var providerScratchDirectoryPrefix: String {
        switch product {
        case .repoPromptCE: "RepoPrompt"
        case .minibrainAgent: mcpServerName
        }
    }

    /// Launch prompt scratch, relative to the temporary directory.
    var discoveryScratchDirectoryName: String {
        switch product {
        case .repoPromptCE: "RepoPromptDiscover"
        case .minibrainAgent: "\(applicationStateDirectoryName)/Discover"
        }
    }

    var headlessChildDirectoryPrefix: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "rpce-h-"
        case (.minibrainAgent, .debug): "mbd-h-"
        case (.minibrainAgent, .release): "mb-h-"
        }
    }

    var headlessReadSlotDirectoryName: String {
        switch product {
        case .repoPromptCE: "repoprompt-ce-headless-file-reads"
        case .minibrainAgent: "\(pathCLICommandName)-headless-file-reads"
        }
    }

    var socketOwnershipRecordPrefix: String {
        switch product {
        case .repoPromptCE: "repoprompt-ce-socket-identity-v1"
        case .minibrainAgent: "\(pathCLICommandName)-socket-identity-v1"
        }
    }

    // MARK: - System routing

    var urlScheme: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "repoprompt-ce"
        case (.minibrainAgent, .debug): "minibrain-agent-debug"
        case (.minibrainAgent, .release): "minibrain-agent"
        }
    }

    /// Schemes accepted for links created by earlier releases, never generated.
    var legacyURLSchemes: [String] {
        switch product {
        case .repoPromptCE: ["repoprompt"]
        case .minibrainAgent: []
        }
    }

    /// Follows the bundle identifier. Items indexed under another suffix stay untouched.
    var spotlightDomainSuffix: String {
        switch product {
        case .repoPromptCE: "open-windows"
        case .minibrainAgent: "b15.open-windows"
        }
    }

    /// Leads notification request and thread identifiers.
    var notificationIdentifierPrefix: String {
        switch product {
        case .repoPromptCE: "rp."
        case .minibrainAgent: "\(workflowCommandPrefix)b15."
        }
    }

    /// Darwin notifications reach every process on the Mac, so each product posts its own.
    var fontScaleNotificationName: String {
        switch product {
        case .repoPromptCE: "com.repoprompt.fontScaleDidChange"
        case .minibrainAgent: "\(preferencesDomain).fontScaleDidChange"
        }
    }

    /// The unified logging subsystem people filter by when they collect logs.
    var logSubsystem: String {
        switch product {
        case .repoPromptCE: "com.pvncher.repoprompt.ce"
        case .minibrainAgent: preferencesDomain
        }
    }

    var spotlightItemPrefix: String {
        switch product {
        case .repoPromptCE: "rpce.spotlight.v1."
        case .minibrainAgent: "\(workflowCommandPrefix)spotlight.v1."
        }
    }

    // MARK: - Updates

    /// The only feed a signed build accepts. RepoPrompt CE's is the one builds up to 67 read. It never
    /// moves past build 67, and only a Make Work signature starts the updater.
    var updateFeedURL: String {
        switch product {
        case .repoPromptCE: "https://raw.githubusercontent.com/make-work/agent-updates/main/stable/appcast.xml"
        case .minibrainAgent: "https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/stable/appcast.xml"
        }
    }

    // MARK: - Git

    var worktreeContainerDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): ".repoprompt-worktrees"
        case (.minibrainAgent, .debug): ".minibrain-debug-worktrees"
        case (.minibrainAgent, .release): ".minibrain-worktrees"
        }
    }

    /// Leads generated worktree directories (`rp-agent-…`) and branches (`rp/agent/…`).
    var worktreeNamePrefix: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _): "rp"
        case (.minibrainAgent, .debug): "mba-debug"
        case (.minibrainAgent, .release): "mba"
        }
    }

    var worktreeMutexDirectoryName: String {
        switch product {
        case .repoPromptCE: "repoprompt-mutex"
        case .minibrainAgent: "\(pathCLICommandName)-mutex"
        }
    }
}
