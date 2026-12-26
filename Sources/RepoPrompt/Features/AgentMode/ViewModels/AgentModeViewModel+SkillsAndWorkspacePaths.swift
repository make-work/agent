import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    private func w25_isSlashSkillContextCurrent(
        explicitTabID: UUID?,
        sourceTabID: UUID?,
        persistentBinding: AgentPersistentSessionBindingIdentity?,
        agentKind: AgentProviderKind
    ) -> Bool {
        if let sourceTabID, persistentBinding != nil || explicitTabID != nil {
            return explicitTabID == nil
                ? currentTabID == sourceTabID
                : (persistentBinding == nil || workspaceManager?.activeWorkspaceID == persistentBinding?.workspaceID)
        }
        return explicitTabID == nil
            && currentTabID == sourceTabID
            && selectedAgent == agentKind
    }

    private func w25_matchesSkillCatalogContext(paths: [String], tabID: UUID?, agent: AgentProviderKind) -> Bool {
        currentWorkspacePaths() == paths && currentTabID == tabID && activeSelectedAgentSnapshot() == agent
    }

    func slashSkillSuggestions(for query: String, tabID explicitTabID: UUID? = nil) async -> [MentionSuggestion] {
        let currentTabSnapshot = currentTabID
        let activeWorkspaceID = workspaceManager?.activeWorkspaceID
        let fallbackAgent = selectedAgent
        let fallbackState = runState
        let paths = currentWorkspacePaths()
        return await runtimeHost.w25_slashSkillSuggestions(
            query: query,
            explicitTabID: explicitTabID,
            currentTabID: currentTabSnapshot,
            activeWorkspaceID: activeWorkspaceID,
            fallbackSelectedAgent: fallbackAgent,
            fallbackRunState: fallbackState,
            workspacePaths: paths,
            suggestionLimit: Self.slashSkillSuggestionLimit,
            perfRecorder: perfRecorder,
            claudeSuggestionsFormatter: { q, commands, canCompact in
                Self.claudeSlashCommandSuggestions(for: q, runtimeCommands: commands, canCompact: canCompact)
            },
            claudeMerger: { native, skills, q in
                Self.mergeClaudeSlashSuggestions(native: native, skills: skills, query: q)
            },
            mainContextIsCurrent: { [weak self] sourceTabID, persistentBinding, agentKind in
                await self?.w25_isSlashSkillContextCurrent(
                    explicitTabID: explicitTabID,
                    sourceTabID: sourceTabID,
                    persistentBinding: persistentBinding,
                    agentKind: agentKind
                ) ?? false
            }
        )
    }

    /// Use advertised headless commands, not the interactive terminal's command catalog.
    /// A stored provider conversation permits /compact even without a live runtime.
    nonisolated static func claudeSlashCommandSuggestions(
        for query: String,
        runtimeCommands: [NativeAgentRuntimeSlashCommand],
        canCompact: Bool
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let compact = NativeAgentRuntimeSlashCommand(
            name: AgentProviderControlCommand.Kind.compact.rawValue,
            description: "Compact Claude Code conversation context",
            argumentHint: "",
            builtin: true
        )
        // Honor the runtime's builtin marker when multiple rows share a name. Prefer
        // runtime metadata over the compact fallback so argument hints are not lost.
        let commands = runtimeCommands.filter(\.builtin) + runtimeCommands + (canCompact ? [compact] : [])
        let exactCommands = commands.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedQuery
        }
        let compactCommands = commands.filter { $0.name.lowercased() == compact.name }
        var seen: Set<String> = []
        return (exactCommands + compactCommands + commands).compactMap { command -> MentionSuggestion? in
            let name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedName = name.lowercased()
            guard !name.isEmpty, normalizedName.hasPrefix(normalizedQuery),
                  normalizedName != compact.name || canCompact,
                  seen.insert(normalizedName).inserted
            else { return nil }
            let subtitle = [command.description, command.argumentHint]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " — ")
            return MentionSuggestion(
                displayName: "/\(name)",
                relativePath: name,
                kind: .skill,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                submitsOnExactEnter: (command.builtin || normalizedName == compact.name)
                    && command.argumentHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        // Apply the cap only after merging with local skills.
    }

    nonisolated static func mergeClaudeSlashSuggestions(
        native: [MentionSuggestion],
        skills: [MentionSuggestion],
        query: String
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen: Set<String> = []
        var merged: [MentionSuggestion] = []
        func append(_ suggestion: MentionSuggestion) {
            if seen.insert(suggestion.relativePath.lowercased()).inserted {
                merged.append(suggestion)
            }
        }
        // Exact matches stay first; interleaving then guarantees skills a share of the menu.
        for suggestion in native + skills where suggestion.relativePath.lowercased() == normalizedQuery {
            append(suggestion)
        }
        for index in 0 ..< max(native.count, skills.count) {
            if native.indices.contains(index) { append(native[index]) }
            if skills.indices.contains(index) { append(skills[index]) }
        }
        return Array(merged.prefix(Self.slashSkillSuggestionLimit))
    }

    private func w25_worktreeBindings(for session: TabSession) -> [AgentSessionWorktreeBinding] {
        guard let tabID = w25_tabID(for: session) else { return [] }
        return w25_tabSessionSnapshotsByTabID[tabID]?.worktreeBindings ?? []
    }

    func effectiveWorkspacePath(for session: TabSession) throws -> String? {
        try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: w25_worktreeBindings(for: session),
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func codexRuntimeWorkspacePaths(for session: TabSession) throws -> CodexRuntimeWorkspacePaths {
        try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
            bindings: w25_worktreeBindings(for: session),
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func primaryExecutionBinding(for session: TabSession) -> AgentSessionWorktreeBinding? {
        Self.primaryExecutionBinding(
            in: w25_worktreeBindings(for: session),
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func primaryExecutionWorktreeIndicator(forTabID tabID: UUID) -> AgentWorktreeIndicator? {
        let fallbackWorkspacePath = workspacePathProvider()
        if let snapshot = w25_tabSessionSnapshotsByTabID[tabID],
           let binding = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
               in: snapshot.worktreeBindings,
               fallbackWorkspacePath: fallbackWorkspacePath
           )
        {
            return AgentWorktreeIndicatorResolver.indicator(for: binding.summary)
        }
        let fallbackSummaries: [AgentSessionWorktreeBindingSummary] = if let scopeID = w25_runtimeScopeID,
                                                                         let entry = sessionDirectory.snapshot.entry(scopeID: scopeID, tabID: tabID),
                                                                         !entry.worktreeBindingSummaries.isEmpty
        {
            entry.worktreeBindingSummaries
        } else {
            worktreeBindingSummaries(forTabID: tabID)
        }
        let indicators = AgentWorktreeIndicatorResolver.indicators(for: fallbackSummaries)
        let primaryWorkspacePath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(fallbackWorkspacePath)
        return primaryWorkspacePath.flatMap { primaryPath in
            indicators.first {
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) == primaryPath
            }
        } ?? (primaryWorkspacePath == nil && indicators.count == 1 ? indicators[0] : nil)
    }

    static func primaryExecutionBinding(
        in bindings: [AgentSessionWorktreeBinding],
        fallbackWorkspacePath: String?
    ) -> AgentSessionWorktreeBinding? {
        AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
            in: bindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private func currentWorkspacePath() -> String? {
        AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
    }

    /// Returns all repo paths from the active workspace for skill discovery.
    /// Unlike `currentWorkspacePath()` which returns only the first root,
    /// this returns every loaded root so skills from all directories are discovered.
    func currentWorkspacePaths() -> [String] {
        guard let paths = workspaceManager?.activeWorkspace?.repoPaths else {
            return currentWorkspacePath().map { [$0] } ?? []
        }
        return paths.compactMap { rawPath in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
    }

    private func activeSelectedAgentSnapshot() -> AgentProviderKind {
        currentTabID.flatMap {
            runtimeHost.scope.liveSessionMirror(forTabID: $0)?.selectedAgent
                ?? w25_tabSessionSnapshotsByTabID[$0]?.selectedAgent
        } ?? selectedAgent
    }

    private func refreshSkillCatalog(
        force: Bool,
        agentKind: AgentProviderKind? = nil,
        shouldPublish: (@Sendable () async -> Bool)? = nil
    ) async {
        let paths = currentWorkspacePaths()
        let fallbackAgent = activeSelectedAgentSnapshot()
        await runtimeHost.w25_refreshSkillCatalog(
            workspacePaths: paths,
            agentKind: agentKind,
            fallbackAgent: fallbackAgent,
            currentTabID: currentTabID,
            force: force,
            shouldPublishOnMain: shouldPublish
        )
    }

    /// Rescans unless another holder of the entry already has. The scan may finish after this window
    /// has moved to another project or provider, and must not bring the previous skills back.
    func refreshSkillCatalogAfterFileChange() async {
        let paths = currentWorkspacePaths()
        let tabID = currentTabID
        let agent = activeSelectedAgentSnapshot()
        await runtimeHost.w25_refreshSkillCatalog(
            workspacePaths: paths,
            agentKind: agent,
            fallbackAgent: agent,
            currentTabID: tabID,
            force: false,
            shouldPublishOnMain: { [weak self] in
                await self?.w25_matchesSkillCatalogContext(paths: paths, tabID: tabID, agent: agent) ?? false
            }
        )
    }

    func scheduleInitialSkillCatalogRefresh() {
        let paths = currentWorkspacePaths()
        let agent = activeSelectedAgentSnapshot()
        let tabID = currentTabID
        Task { [runtimeHost] in
            await runtimeHost.w25_refreshSkillCatalog(
                workspacePaths: paths,
                agentKind: agent,
                fallbackAgent: agent,
                currentTabID: tabID,
                force: false
            )
        }
    }

    func scheduleSkillCatalogRefresh(agentKind: AgentProviderKind? = nil) {
        let paths = currentWorkspacePaths()
        let fallbackAgent = activeSelectedAgentSnapshot()
        let tabID = currentTabID
        Task { [runtimeHost] in
            await runtimeHost.w25_scheduleSkillCatalogRefresh(
                workspacePaths: paths,
                agentKind: agentKind,
                fallbackAgent: fallbackAgent,
                currentTabID: tabID
            )
        }
    }

    // MARK: - Skill catalog FS-delta filtering

    /// Returns `true` when a workspace file-system delta touches a path relevant to skill discovery.
    func containsSkillPathDelta(_ event: WorkspaceFileSystemDeltaEvent) -> Bool {
        Self.isSkillCatalogRelevant(relativePath: FileSystemDeltaPreparation.standardizedRelativePath(for: event.delta))
    }

    /// Determines whether a relative path falls within a skill or command directory tree.
    ///
    /// Returns `true` for:
    /// - Any `SKILL.md` file (case-insensitive) under `.agents/skills/` or `.claude/skills/`
    /// - Any immediate child directory of those skill roots (covers directory add/remove
    ///   when the `SKILL.md` delta may arrive separately or be coalesced away)
    /// - Any `.md` file under `.claude/commands/` or `.agents/slash/` (legacy flat commands)
    /// - Any immediate child file/directory of those legacy roots
    static func isSkillCatalogRelevant(relativePath: String) -> Bool {
        AgentSkillCatalogPathFilter.isRelevant(relativePath: relativePath)
    }
}
