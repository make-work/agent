import Darwin
import Foundation

/// Shared filesystem and stable-name authority for RepoPrompt MCP products.
///
/// Explicit identities remain available to tests and tooling; `current` is the
/// compile-time identity used by application-state writers.
public struct MCPFilesystemIdentity: Equatable, Sendable {
    public enum Product: String, Sendable {
        case repoPromptCE
        case minibrainAgent
    }

    public enum BuildFlavor: String, Sendable {
        case debug
        case release
    }

    // The one product and build-flavor selection for app, CLI, and shared state writers.
    #if MINIBRAIN_AGENT && DEBUG
        public static let current = minibrainAgent(.debug)
    #elseif MINIBRAIN_AGENT
        public static let current = minibrainAgent(.release)
    #elseif DEBUG
        public static let current = repoPromptCE(.debug)
    #else
        public static let current = repoPromptCE(.release)
    #endif

    public static let currentProtocolVersion = 7

    public let product: Product
    public let buildFlavor: BuildFlavor
    public let protocolVersion: Int

    public init(
        product: Product,
        buildFlavor: BuildFlavor,
        protocolVersion: Int = Self.currentProtocolVersion
    ) {
        self.product = product
        self.buildFlavor = buildFlavor
        self.protocolVersion = protocolVersion
    }

    public static func repoPromptCE(_ buildFlavor: BuildFlavor) -> Self {
        Self(product: .repoPromptCE, buildFlavor: buildFlavor)
    }

    public static func minibrainAgent(_ buildFlavor: BuildFlavor) -> Self {
        Self(product: .minibrainAgent, buildFlavor: buildFlavor)
    }

    public var socketDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _):
            "repoprompt-ce-mcp"
        case (.minibrainAgent, .debug):
            "minibrain-agent-mcp-d"
        case (.minibrainAgent, .release):
            "minibrain-agent-mcp"
        }
    }

    public var bootstrapSocketName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "repoprompt-ce-D-\(protocolVersion).sock"
        case (.repoPromptCE, .release):
            "repoprompt-ce-\(protocolVersion).sock"
        case (.minibrainAgent, .debug):
            "minibrain-agent-D-\(protocolVersion).sock"
        case (.minibrainAgent, .release):
            "minibrain-agent-\(protocolVersion).sock"
        }
    }

    public var externalEventsDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "MCPEvents-CE-D-\(protocolVersion)"
        case (.repoPromptCE, .release):
            "MCPEvents-CE-\(protocolVersion)"
        case (.minibrainAgent, .debug):
            "MCPEvents-MBA-D-\(protocolVersion)"
        case (.minibrainAgent, .release):
            "MCPEvents-MBA-\(protocolVersion)"
        }
    }

    public var applicationSupportDirectoryName: String {
        switch product {
        case .repoPromptCE: "RepoPrompt CE"
        case .minibrainAgent: applicationStateDirectoryName
        }
    }

    /// Mutable session/settings state must not share the release app's files.
    /// Already flavor-namespaced MCP discovery and installation paths stay stable.
    public var applicationStateDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .release): "RepoPrompt CE"
        case (.repoPromptCE, .debug): "RepoPrompt CE Debug"
        case (.minibrainAgent, .debug): "Minibrain Agent Debug"
        case (.minibrainAgent, .release): "Minibrain Agent"
        }
    }

    public var killSignalsDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "MCPKillSignals-CE-D-\(protocolVersion)"
        case (.repoPromptCE, .release):
            "MCPKillSignals-CE-\(protocolVersion)"
        case (.minibrainAgent, .debug):
            "MCPKillSignals-MBA-D-\(protocolVersion)"
        case (.minibrainAgent, .release):
            "MCPKillSignals-MBA-\(protocolVersion)"
        }
    }

    public var stableWrapperConfigFileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "discovery_debug.json"
        case (.repoPromptCE, .release):
            "discovery.json"
        case (.minibrainAgent, .debug):
            "discovery_debug.json"
        case (.minibrainAgent, .release):
            "discovery.json"
        }
    }

    public var networkConfigFileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "mcp-config_debug.json"
        case (.repoPromptCE, .release):
            "mcp-config.json"
        case (.minibrainAgent, .debug):
            "mcp-config_debug.json"
        case (.minibrainAgent, .release):
            "mcp-config.json"
        }
    }

    public var routingStateFileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "mcp-routing_debug.json"
        case (.repoPromptCE, .release):
            "mcp-routing.json"
        case (.minibrainAgent, .debug):
            "mcp-routing_debug.json"
        case (.minibrainAgent, .release):
            "mcp-routing.json"
        }
    }

    public var userSpaceCLIFileName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "repoprompt_ce_cli_debug"
        case (.repoPromptCE, .release):
            "repoprompt_ce_cli"
        case (.minibrainAgent, _):
            pathCLICommandName
        }
    }

    public var pathCLICommandName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "rpce-cli-debug"
        case (.repoPromptCE, .release):
            "rpce-cli"
        case (.minibrainAgent, .debug):
            "minibrain-agent-debug"
        case (.minibrainAgent, .release):
            "minibrain-agent"
        }
    }

    public var claudeWrapperCommandName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, .debug):
            "claude-rpce-debug"
        case (.repoPromptCE, .release):
            "claude-rpce"
        case (.minibrainAgent, .debug):
            "claude-minibrain-agent-debug"
        case (.minibrainAgent, .release):
            "claude-minibrain-agent"
        }
    }

    public func socketDirectoryURL(userID: uid_t = getuid()) -> URL {
        URL(fileURLWithPath: "/tmp/\(socketDirectoryName)-\(userID)", isDirectory: true)
    }

    public func bootstrapSocketURL(userID: uid_t = getuid()) -> URL {
        socketDirectoryURL(userID: userID).appendingPathComponent(bootstrapSocketName, isDirectory: false)
    }

    public func applicationSupportRootURL(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(applicationSupportDirectoryName, isDirectory: true)
    }

    public func temporaryRootURL(fileManager: FileManager = .default) -> URL {
        fileManager.temporaryDirectory
            .appendingPathComponent(applicationSupportDirectoryName, isDirectory: true)
    }

    public func configDirectoryURL(fileManager: FileManager = .default) -> URL {
        applicationSupportRootURL(fileManager: fileManager)
            .appendingPathComponent("MCP", isDirectory: true)
    }

    public func stableWrapperConfigURL(fileManager: FileManager = .default) -> URL {
        configDirectoryURL(fileManager: fileManager)
            .appendingPathComponent(stableWrapperConfigFileName, isDirectory: false)
    }

    public func launchConfigDirectoryURL(fileManager: FileManager = .default) -> URL {
        configDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("LaunchConfigs", isDirectory: true)
    }

    public func externalEventsDirectoryURL(fileManager: FileManager = .default) -> URL {
        applicationSupportRootURL(fileManager: fileManager)
            .appendingPathComponent(externalEventsDirectoryName, isDirectory: true)
    }

    public func killSignalsDirectoryURL(fileManager: FileManager = .default) -> URL {
        applicationSupportRootURL(fileManager: fileManager)
            .appendingPathComponent(killSignalsDirectoryName, isDirectory: true)
    }

    public func networkConfigURL(fileManager: FileManager = .default) -> URL {
        configDirectoryURL(fileManager: fileManager)
            .appendingPathComponent(networkConfigFileName, isDirectory: false)
    }

    public func routingStateURL(fileManager: FileManager = .default) -> URL {
        configDirectoryURL(fileManager: fileManager)
            .appendingPathComponent(routingStateFileName, isDirectory: false)
    }

    /// User-space CLI directory relative to the home directory.
    public var userSpaceCLIDirectoryName: String {
        switch (product, buildFlavor) {
        case (.repoPromptCE, _):
            "RepoPrompt"
        case (.minibrainAgent, .debug):
            ".minibrain-debug/bin"
        case (.minibrainAgent, .release):
            ".minibrain/bin"
        }
    }

    public func userSpaceCLIURL(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(userSpaceCLIDirectoryName, isDirectory: true)
            .appendingPathComponent(userSpaceCLIFileName, isDirectory: false)
    }
}
