import Foundation
import RepoPromptShared

enum TabSection: String, CaseIterable {
    case setup = "Setup"
    case agents = "Agents"
    case content = "Content"
    case app = "App"

    var tabs: [SettingsTab] {
        switch self {
        case .setup: [.setupWizard, .cliProviders, .agentModels, .agentPermissions, .agentsMap, .mcp, .remote]
        case .agents: [.chats, .agentWorkflows, .contextBuilder, .automaticWakes, .operatorPresence]
        case .content: [.manageWorkspaces, .filesAndFolders, .workflowPresets]
        case .app: [.appearance, .notifications, .keyboardShortcuts, .licenseUpdates]
        }
    }
}

/// Each selection is a new reveal, even if the user repeats the same search.
struct ProviderReveal: Equatable {
    private let id = UUID()
    let tab: SettingsTab
    let query: String

    init?(tab: SettingsTab, query: String) {
        guard tab == .cliProviders || tab == .apiGeneral, !query.isEmpty else { return nil }
        self.tab = tab
        self.query = query
    }

    func forPage(_ page: SettingsTab) -> Self? {
        page == tab ? self : nil
    }
}

/// Stable link IDs include subpages and pre-consolidation aliases.
enum SettingsTab: String, CaseIterable {
    case setupWizard
    case chats
    case filesAndFolders
    case projectHooks
    case environment
    case workspaceLinks
    case packaging
    case appearance
    case licenseUpdates
    case mcp
    case mcpTools
    case permissions
    case keyboardShortcuts
    case advanced
    case experimental
    case remote
    case notifications
    case apiGeneral
    case openRouter
    case customProvider
    case modelOverrides
    case cliProviders
    case promptOrder
    case manageWorkspaces
    case managePresets
    case modelPresets
    case workflowPresets
    case copyPresets
    case chatPresets
    case contextBuilder
    case automaticWakes
    case operatorPresence
    case agentsMap
    case agentMode
    case agentModels
    case agentPermissions
    case agentWorkflows

    var title: String {
        switch self {
        case .setupWizard: "Setup Wizard"
        case .chats: "Chats"
        case .filesAndFolders: "Files & Folders"
        case .projectHooks: "Project hooks"
        case .environment: "Environment"
        case .workspaceLinks: "Open with a link"
        case .packaging: "Packaging & saved prompts"
        case .appearance: "Appearance"
        case .licenseUpdates: "Updates"
        case .mcp: "MCP Server"
        case .mcpTools: "Tools"
        case .permissions: "Workspace Approvals"
        case .keyboardShortcuts: "Keyboard Shortcuts"
        case .advanced: "Advanced"
        case .experimental: "Experimental"
        case .remote: "Remote Access"
        case .notifications: "Notifications"
        case .apiGeneral: "API keys"
        case .openRouter: "OpenRouter"
        case .customProvider: "Custom API"
        case .modelOverrides: "Model options"
        case .cliProviders: "Providers"
        case .promptOrder: "Copy order"
        case .manageWorkspaces: "Workspaces"
        case .managePresets: "File presets"
        case .modelPresets: "Oracle presets"
        case .workflowPresets: "Prompts"
        case .copyPresets: "Copy Presets"
        case .chatPresets: "Chat Presets"
        case .contextBuilder: "Context Builder"
        case .automaticWakes: "Auto-wake"
        case .operatorPresence: "My Presence"
        case .agentsMap: AgentsMapDirectSend.displayName
        case .agentMode: "Overview"
        case .agentModels: "Default Models"
        case .agentPermissions: "Permissions"
        case .agentWorkflows: "Workflows"
        }
    }

    var iconName: String {
        switch self {
        case .setupWizard: "wand.and.stars"
        case .chats: "bubble.left.and.bubble.right"
        case .filesAndFolders: "folder"
        case .projectHooks: "checkmark.shield"
        case .environment: "terminal"
        case .workspaceLinks: "link"
        case .packaging: "shippingbox"
        case .appearance: "paintbrush"
        case .licenseUpdates: "arrow.down.circle"
        case .mcp: "server.rack"
        case .mcpTools: "wrench.and.screwdriver"
        case .permissions: "shield.checkered"
        case .keyboardShortcuts: "keyboard"
        case .advanced: "gearshape.2"
        case .experimental: "flask"
        case .remote: "antenna.radiowaves.left.and.right"
        case .notifications: "bell.badge"
        case .apiGeneral: "key"
        case .openRouter: "network"
        case .customProvider: "server.rack"
        case .modelOverrides: "slider.horizontal.3"
        case .cliProviders: "terminal"
        case .promptOrder: "list.bullet.indent"
        case .manageWorkspaces: "rectangle.stack"
        case .managePresets: "list.star"
        case .modelPresets: "cpu.fill"
        case .workflowPresets: "rectangle.stack.badge.person.crop"
        case .copyPresets: "doc.on.clipboard"
        case .chatPresets: "bubble.left.and.bubble.right"
        case .contextBuilder: "sparkles"
        case .automaticWakes: "alarm"
        case .operatorPresence: "person.wave.2"
        case .agentsMap: "map"
        case .agentMode: "brain.head.profile"
        case .agentModels: "brain"
        case .agentPermissions: "lock.shield"
        case .agentWorkflows: "bolt.fill"
        }
    }

    var destination: SettingsTab {
        switch self {
        case .agentMode: .setupWizard
        case .copyPresets, .chatPresets: .workflowPresets
        default: self
        }
    }

    /// Only one of these pages is mounted at a time. Listing a provider or
    /// workspace in search must never load its settings or start its workers.
    private static let groups: [[SettingsTab]] = [
        [.cliProviders, .apiGeneral, .openRouter, .customProvider, .environment],
        [.agentModels, .modelPresets, .modelOverrides],
        [.agentPermissions, .projectHooks],
        [.mcp, .mcpTools, .permissions],
        [.manageWorkspaces, .managePresets, .workspaceLinks],
        [.workflowPresets, .promptOrder, .packaging]
    ]

    var pages: [SettingsTab] {
        Self.groups.first { $0.contains(destination) } ?? [destination]
    }

    var sidebarTab: SettingsTab {
        pages.first ?? destination
    }

    var section: TabSection? {
        TabSection.allCases.first { $0.tabs.contains(sidebarTab) }
    }

    var pageTitle: String {
        switch self {
        case .cliProviders: "Agent CLIs"
        case .agentModels: "Defaults"
        case .agentPermissions: "Agent access"
        case .mcp: "Server"
        case .manageWorkspaces: "Library"
        case .workflowPresets: "Presets"
        default: title
        }
    }

    var searchTitle: String {
        sidebarTab == self ? title : "\(sidebarTab.title) › \(title)"
    }

    /// Settings-only visibility for the legacy Built-in Chat Model group.
    /// RepoPrompt CE still ships the built-in chat UI; Minibrain Agent does not.
    static func showsBuiltInChatModelSettings(for product: MCPFilesystemIdentity.Product) -> Bool {
        product == .repoPromptCE
    }

    static func searchResults(for text: String) -> [SettingsTab] {
        searchResults(for: text, product: MCPFilesystemIdentity.current.product)
    }

    static func searchResults(for text: String, product: MCPFilesystemIdentity.Product) -> [SettingsTab] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        func tags(_ tab: SettingsTab) -> [String] {
            tab == .agentModels ? Self.agentModelsSearchTags(for: product) : tab.searchTags
        }
        return allCases.filter { tab in
            switch tab {
            case .agentMode, .advanced, .experimental: false
            case .copyPresets, .chatPresets:
                tab.title.lowercased() == query || (tags(tab).contains(query) && !tags(.workflowPresets).contains(query))
            case .workflowPresets where query == "copy presets" || query == "chat presets": false
            default:
                tab.title.lowercased().contains(query) || tags(tab).contains { $0.lowercased().contains(query) }
            }
        }.sorted { $0.searchTitle < $1.searchTitle }
    }

    private static func agentModelsSearchTags(for product: MCPFilesystemIdentity.Product) -> [String] {
        var tags = [
            "model selection policy", "effort",
            "agent models",
            "default models",
            "model guidance",
            "model options",
            "oracle model",
            "planning model",
            "context builder agent",
            "sub-agent role defaults",
            "sub-agent roles",
            "sub agent roles",
            "subagent role defaults",
            "subagent roles",
            "agent role defaults",
            "agent roles",
            "task labels",
            "default assistant",
            "developer",
            "planner & designer",
            "explorer",
            "explore",
            "engineer",
            "pair",
            "design",
            "oracle model presets",
            "model selection",
            "model destinations"
        ]
        if showsBuiltInChatModelSettings(for: product) {
            tags.append("chat model")
        }
        return tags
    }

    var searchTags: [String] {
        switch self {
        case .appearance:
            [
                "experimental features", "turn off", "toolbar buttons", "interview", "computer use", "sidebar branch switcher", "tooltips", "spell check", "file picker", "dates",
                "appearance",
                "theme",
                "dark",
                "light",
                "font",
                "text size",
                "colors",
                "look and feel",
                "visual",
                "display",
                "window",
                "interface",
                "ui",
                "design",
                "style"
            ]
        case .licenseUpdates:
            ["updates", "check for updates", "auto update", "include alpha releases", "sparkle"]
        case .keyboardShortcuts:
            [
                "advanced settings",
                "keyboard",
                "shortcut",
                "shortcuts",
                "hotkey",
                "hotkeys",
                "keybinding",
                "keybindings",
                "key binding",
                "global shortcut",
                "remap",
                "rebind",
                "compose tab shortcut",
                "preset shortcut",
                "command option",
                "workspace save shortcut",
                "font size shortcut",
                "agent shortcut"
            ]
        case .advanced, .experimental: []
        case .setupWizard:
            ["overview", "agent mode", "behavior", "agent settings", "first launch", "setup guide", "onboarding", "get started"]
        case .chats:
            [
                "advanced settings",
                "experimental features", "turn off", "spotlight search", "session history", "time tracking", "idle threshold",
                "default subagent wait", "sub-agent supervision", "provider conversation cleanup", "archive", "delete a chat", "handoff instructions",
                "agent chats", "compose tabs", "show mcp-created chats", "mcp-created chats", "compose tabs without agent sessions",
                "sessionless compose tabs", "show compose tabs", "agent session visibility", "show chats created by mcp tools"
            ]
        case .filesAndFolders:
            [
                "advanced settings",
                "folder scanning",
                "gitignore",
                ".repo_ignore",
                ".cursorignore",
                "nested ignore files",
                "empty folders",
                "show folders",
                "file system",
                "refresh",
                "symlinks",
                "symbolic links"
            ]
        case .environment:
            ["provider environment filtering", "environment variables", "withhold", "pass-through", "exceptions"]
        case .projectHooks:
            ["codex project-hook approval", "codex project hooks", "trust", "strict mode"]
        case .workspaceLinks:
            ["advanced settings", "url scheme", "url opener", "deep links", "\(AppDeepLinkURLScheme.canonical)://", "open links"]
        case .packaging:
            [
                "advanced settings", "file paths", "path display", "relative paths", "absolute paths", "instructions", "system prompt",
                "default prompt", "claude.md", "ai behavior", "ai instructions", "custom instructions", "datetime", "timestamp",
                "include datetime", "user instructions", "saved prompts", "export prompts", "import prompts", "reset prompts",
                "manage prompts", "prompt templates", "backup prompts"
            ]
        case .remote:
            [
                "experimental features", "turn off", "mobile remote", "remote access",
                "remote",
                "remote control",
                "phone",
                "mobile",
                "pairing",
                "devices",
                "nickname",
                "qr code",
                "bonjour",
                "local network",
                "https",
                "tls",
                "gateway",
                "read only",
                "observe"
            ]
        case .notifications:
            [
                "notifications",
                "alerts",
                "banner",
                "badge",
                "dock",
                "approve",
                "approval",
                "reply",
                "question",
                "turn complete",
                "sound"
            ]
        case .apiGeneral:
            [
                "api providers", "custom base url", "openai base url", "service tier", "azure deployments", "xai",
                "api",
                "api key",
                "api keys",
                "providers",
                "add provider",
                "configure provider",
                "openai",
                "anthropic",
                "claude",
                "gpt",
                "gpt-4",
                "gpt-4o",
                "gpt-3.5",
                "claude-3",
                "claude-3.5",
                "sonnet",
                "opus",
                "haiku",
                "gemini",
                "google",
                "azure",
                "azure openai",
                "other api provider support",
                "other api providers",
                "deepseek",
                "groq",
                "grok",
                "fireworks",
                "ollama",
                "local",
                "add api key",
                "manage keys",
                "oracle",
                "planning model",
                "glm",
                "claude code glm",
                "z.ai"
            ]
        case .openRouter:
            [
                "openrouter",
                "open router",
                "add openrouter",
                "openrouter key",
                "openrouter models",
                "llama",
                "mistral",
                "mixtral",
                "qwen",
                "deepseek",
                "custom models",
                "model list",
                "openrouter pricing",
                "openrouter credits",
                "model marketplace"
            ]
        case .customProvider:
            [
                "custom",
                "custom provider",
                "custom api",
                "add custom provider",
                "api endpoint",
                "custom endpoint",
                "self-hosted",
                "local api",
                "company api",
                "private api",
                "custom url",
                "base url",
                "custom headers"
            ]
        case .modelOverrides:
            [
                "model config", "diff models", "rewrite files", "allow rewrite", "rewrite entire files",
                "model",
                "model config",
                "model configuration",
                "temperature",
                "creativity",
                "response length",
                "max tokens",
                "context window",
                "model parameters",
                "model settings",
                "override model",
                "custom parameters"
            ]
        case .cliProviders:
            [
                "agent clis", "sign in", "subscription", "allowance", "quota", "runtime", "connected", "chatgpt", "device code",
                "codex runtime", "custom executable", "claude prompt delivery", "sys prompt packaging", "moonshot", "custom claude", "custom compatible", "custom backend", "cc custom", "agy",
                "cli",
                "cli providers",
                "command line",
                "terminal",
                "claude code",
                "codex",
                "claude cli",
                "codex cli",
                "context window",
                "claude max",
                "sourcegraph",
                "cli tools",
                "local cli",
                "cli authentication",
                "claude login",
                "codex login",
                "test connection",
                "cli connection",
                "command line tools",
                "agent mode",
                "opencode",
                "opencode cli",
                "cursor",
                "cursor cli",
                "google antigravity",
                "devin cli",
                "grok build",
                "compatible backend support",
                "compatible backends",
                "kimi",
                "kimi code",
                "glm",
                "z.ai",
                "zai",
                "claude code glm",
                "anthropic glm"
            ]
        case .promptOrder:
            [
                "copy prompt order",
                "prompt order",
                "copy prompt order",
                "prompt priority",
                "prompt sequence",
                "reorder prompts",
                "arrange prompts",
                "prompt organization",
                "prompt hierarchy",
                "copy order"
            ]
        case .mcp:
            [
                "mcp",
                "mcp server",
                "model context protocol",
                "enable mcp",
                "disable mcp",
                "mcp connection",
                "mcp status",
                "connect mcp",
                "mcp settings",
                "mcp configuration"
            ]
        case .mcpTools:
            [
                "mcp tools",
                "tools",
                "tool availability",
                "tool toggles",
                "enable tool",
                "disable tool",
                "tool access",
                "tool list",
                "tool permissions",
                "mcp tool settings"
            ]
        case .permissions:
            [
                "permissions",
                "workspace permissions",
                "workspace approvals",
                "auto approve",
                "approval",
                "trusted clients",
                "allow operations",
                "workspace operations",
                "create workspace",
                "delete workspace",
                "add folder",
                "remove folder",
                "security",
                "trust",
                "authorization"
            ]
        case .modelPresets:
            [
                "model presets",
                "presets",
                "quick switch",
                "model templates",
                "save model",
                "saved models",
                "favorite models",
                "model profiles",
                "quick select",
                "switch models",
                "model shortcuts",
                "preset configurations",
                "oracle model presets"
            ]
        case .manageWorkspaces:
            [
                "workspace",
                "workspaces",
                "manage workspaces",
                "add workspace",
                "delete workspace",
                "rename workspace",
                "switch workspace",
                "open workspace",
                "recent workspaces",
                "workspace settings",
                "project",
                "folder",
                "directory"
            ]
        case .managePresets:
            [
                "presets",
                "manage presets",
                "workspace presets",
                "project presets",
                "preset settings",
                "save preset",
                "delete preset",
                "export preset",
                "import preset",
                "preset templates",
                "default presets"
            ]
        case .workflowPresets:
            [
                "workflow presets",
                "presets",
                "copy presets",
                "chat presets",
                "copy modes",
                "chat modes",
                "clipboard presets",
                "conversation presets",
                "manage presets",
                "manual mode",
                "xml mode",
                "mcp modes",
                "architect mode",
                "code review mode",
                "chat plan",
                "manage copy presets",
                "manage chat presets",
                "create preset",
                "edit preset",
                "copy templates",
                "chat templates",
                "built-in presets",
                "custom presets",
                "workflow templates",
                "copy workflow",
                "chat workflow"
            ]
        case .copyPresets:
            [
                "copy presets",
                "copy modes",
                "export presets",
                "clipboard presets",
                "copy settings",
                "copy configuration",
                "copy templates",
                "manual mode",
                "xml mode",
                "mcp modes",
                "architect mode",
                "code review mode",
                "manage copy presets",
                "create copy preset",
                "edit copy preset",
                "workflow presets"
            ]
        case .chatPresets:
            [
                "chat presets",
                "chat modes",
                "chat settings",
                "chat configuration",
                "chat templates",
                "conversation presets",
                "chat plan",
                "manage chat presets",
                "create chat preset",
                "edit chat preset",
                "auto start chat",
                "chat warnings",
                "chat context",
                "workflow presets"
            ]
        case .contextBuilder:
            [
                "experimental features", "turn off",
                "context builder",
                "context builder agent",
                "token budget",
                "clarifying questions",
                "ui clarifying questions",
                "mcp clarifying questions",
                "question timeout",
                "ask_user timeout",
                "timeout",
                "prompt enhancement",
                "rewrite",
                "augment",
                "preserve",
                "follow-up analysis",
                "plan review question",
                "claude code",
                "codex",
                "analysis budget",
                "selected context",
                "custom prompts",
                "custom instructions",
                "ui runs",
                "mcp runs"
            ]
        case .automaticWakes:
            [
                "automatic wakes",
                "wake settings",
                "auto-wake",
                "auto wake",
                "keep-alive",
                "keep alive",
                "pause all automatic wakes",
                "automatic turns per linked pair",
                "turn limit",
                "linked pair",
                "self wake",
                "wake schedule",
                "claude compaction",
                "context compaction"
            ]
        case .operatorPresence:
            [
                "experimental features", "turn off",
                "operator presence",
                "share my presence with",
                "all agents (excluding subagents)",
                "only overseers and opted-in chats",
                "automatic status",
                "set away after inactivity",
                "set here when i focus agent",
                "announcements",
                "wake idle agents when i go away automatically",
                "here",
                "away",
                "inactivity",
                "i'm here",
                "i'm away"
            ]
        case .agentsMap:
            [
                "experimental features", "turn off", "\(AgentsMapDirectSend.displayName.lowercased()) live updates", "live chat status", "install map", "agents map", "connection", "connect \(AgentsMapDirectSend.displayName.lowercased())", "replace connection", "disconnect"
            ]
        case .agentMode: []
        case .agentModels:
            Self.agentModelsSearchTags(for: MCPFilesystemIdentity.current.product)
        case .agentPermissions:
            [
                "direct agents", "sub-agents", "overseers", "full access", "yolo",
                "agent permissions",
                "permissions",
                "safe managed",
                "sub-agent permissions", "subagents", "inherit provider",
                "force safe",
                "permission mode",
                "bash",
                "claude bash",
                "codex sandbox",
                "acp session mode",
                "mcp strict mode",
                "auto approve",
                "tool search",
                "permission profile",
                "provider permissions"
            ]
        case .agentWorkflows:
            [
                "session cleanup guidance", "housekeeping", "dismiss completed sessions", "cleanup_sessions", "investigate workflow", "refactor workflow", "orchestrate workflow",
                "agent workflows",
                "agent mode workflows",
                "built-in workflows",
                "featured workflows",
                "custom workflow",
                "workflow prompts",
                "cleanup guidance",
                "hide workflow",
                "clone workflow",
                "Workflows folder",
                "session cleanup",
                "built-in workflow prompts"
            ]
        }
    }
}
