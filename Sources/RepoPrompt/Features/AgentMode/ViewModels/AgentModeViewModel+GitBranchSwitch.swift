import Foundation
import RepoPromptAgentRuntime
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptVCS

@MainActor
extension AgentModeViewModel {
    func isAgentRunActive(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        if tabsWithActiveAgentRun.contains(tabID) {
            return true
        }
        if let snapshot = w25_tabSessionSnapshotsByTabID[tabID] {
            return snapshot.runState.isActive
        }
        if let scopeID = w25_runtimeScopeID,
           let entry = sessionDirectory.snapshot.entry(scopeID: scopeID, tabID: tabID)
        {
            return entry.runState.isActive
        }
        return false
    }

    func switchGitBranchFromWorkspaceRoot(
        _ row: AgentWorkspaceRootRow,
        preflight: GitBranchSwitchPreflight,
        gitViewModel: GitViewModel,
        currentTabID: UUID?
    ) async throws -> GitBranchSwitchResult {
        let activeRunAtSwitchStart = isAgentRunActive(tabID: currentTabID)
        let result = try await gitViewModel.switchGitBranch(
            GitBranchSwitchRequest(
                branchName: preflight.targetBranch,
                expectedCurrentBranch: preflight.currentBranch,
                expectedCurrentHead: preflight.currentHead
            ),
            forRootPath: row.fullPath,
            standardizedRootPath: row.standardizedFullPath
        )
        guard result.didSwitch else { return result }
        _ = await workspaceManager?.refreshAfterCheckoutMutation(rootPath: result.rootPath)
        await recordSuccessfulInAppGitBranchSwitch(
            row: row,
            result: result,
            currentTabID: currentTabID,
            activeRunAtSwitchStart: activeRunAtSwitchStart
        )
        return result
    }

    private func recordSuccessfulInAppGitBranchSwitch(
        row: AgentWorkspaceRootRow,
        result: GitBranchSwitchResult,
        currentTabID: UUID?,
        activeRunAtSwitchStart: Bool
    ) async {
        guard let currentTabID else { return }

        // Captured before the metadata update: the new branch can become the effective location
        // label when the binding carries no visual label or worktree name.
        let previousLocation = agentSessionLinkLocationProjection(forTabID: currentTabID)
        let noteText = branchSwitchSystemNote(
            row: row,
            result: result,
            activeRunAtSwitchStart: activeRunAtSwitchStart
        )
        guard let outcome = await runtimeHost.w25_recordInAppGitBranchSwitch(
            tabID: currentTabID,
            isPrimaryRoot: row.isPrimary,
            candidatePaths: branchSwitchCandidatePaths(row: row, result: result),
            branch: result.newBranch,
            head: result.newHead,
            noteText: noteText,
            activeRunAtSwitchStart: activeRunAtSwitchStart
        ) else { return }

        if let snapshot = outcome.snapshot {
            w25_applyTabSessionSnapshot(snapshot)
        }
        if outcome.didAppendNote, let session = sessions[currentTabID] {
            updateBindingsFromSession(session)
        }
        if outcome.didAppendNote || outcome.didUpdateBinding {
            updateWorktreeBindingSummariesInIndex(
                sessionID: outcome.sessionID,
                summaries: outcome.bindingSummaries
            )
            syncSidebarUIState(refresh: true, reason: .metadataUpdated)
            ui.statusPills.update(makeStatusPillsSnapshot())
            requestUIRefresh(tabID: currentTabID, urgent: true)
        }
        if outcome.didUpdateBinding {
            notifyAgentSessionLinkLocationChange(forTabID: currentTabID, from: previousLocation)
        }
    }

    #if DEBUG
        /// The production bookkeeping an in-app branch switch performs once git has already switched.
        ///
        /// Exposed so the oversight location tests drive the real site — including its before/after
        /// effective-label comparison and its notification — rather than calling the notifier
        /// directly, which would prove nothing about the mutation site that has to call it.
        func test_recordSuccessfulInAppGitBranchSwitch(
            row: AgentWorkspaceRootRow,
            result: GitBranchSwitchResult,
            currentTabID: UUID?,
            activeRunAtSwitchStart: Bool = false
        ) {
            guard let currentTabID else { return }
            let previousLocation = agentSessionLinkLocationProjection(forTabID: currentTabID)
            let candidatePaths = branchSwitchCandidatePaths(row: row, result: result)
            if var snapshot = w25_tabSessionSnapshotsByTabID[currentTabID] {
                let updated = Self.updatedWorktreeBindingsAfterBranchSwitch(
                    snapshot.worktreeBindings,
                    switchedCheckoutCandidatePaths: candidatePaths,
                    branch: result.newBranch,
                    head: result.newHead
                )
                if updated.didUpdate {
                    snapshot.worktreeBindings = updated.bindings
                    w25_tabSessionSnapshotsByTabID[currentTabID] = snapshot
                    updateWorktreeBindingSummariesInIndex(
                        sessionID: snapshot.activeAgentSessionID,
                        summaries: updated.bindings.worktreeBindingSummaries
                    )
                    syncSidebarUIState(refresh: true, reason: .metadataUpdated)
                    ui.statusPills.update(makeStatusPillsSnapshot())
                    requestUIRefresh(tabID: currentTabID, urgent: true)
                    notifyAgentSessionLinkLocationChange(forTabID: currentTabID, from: previousLocation)
                }
            }
            Task { [weak self] in
                await self?.recordSuccessfulInAppGitBranchSwitch(
                    row: row,
                    result: result,
                    currentTabID: currentTabID,
                    activeRunAtSwitchStart: activeRunAtSwitchStart
                )
            }
        }
    #endif

    private func branchSwitchCandidatePaths(row: AgentWorkspaceRootRow, result: GitBranchSwitchResult) -> [String] {
        [
            row.gitContext?.worktreePath,
            result.rootPath,
            row.fullPath
        ].compactMap(\.self)
    }

    nonisolated static func branchSwitchIsProviderContextRelevant(
        worktreeBindings: [AgentSessionWorktreeBinding],
        switchedCheckoutCandidatePaths: [String],
        isPrimaryRoot: Bool,
        didUpdateMatchingWorktreeBinding: Bool
    ) -> Bool {
        AgentSessionWorktreeRuntime.branchSwitchIsProviderContextRelevant(
            worktreeBindings: worktreeBindings,
            switchedCheckoutCandidatePaths: switchedCheckoutCandidatePaths,
            isPrimaryRoot: isPrimaryRoot,
            didUpdateMatchingWorktreeBinding: didUpdateMatchingWorktreeBinding
        )
    }

    private func branchSwitchSystemNote(
        row: AgentWorkspaceRootRow,
        result: GitBranchSwitchResult,
        activeRunAtSwitchStart: Bool
    ) -> String {
        let previous = result.previousBranch ?? GitShortRef.detachedLabel(head: result.previousHead)
        var text = "User switched Git branch for workspace root \"\(row.name)\" from \"\(previous)\" to \"\(result.newBranch)\" in \(row.gitContext?.worktreePath ?? result.rootPath) using RepoPrompt. Files in this checkout may have changed during the session."
        if activeRunAtSwitchStart {
            text += " The active run was not stopped, replayed, or rewritten."
        }
        return text
    }

    nonisolated static func updatedWorktreeBindingsAfterBranchSwitch(
        _ bindings: [AgentSessionWorktreeBinding],
        switchedCheckoutCandidatePaths: [String],
        branch: String?,
        head: String?
    ) -> (bindings: [AgentSessionWorktreeBinding], didUpdate: Bool) {
        AgentSessionWorktreeRuntime.updatedWorktreeBindingsAfterBranchSwitch(
            bindings,
            switchedCheckoutCandidatePaths: switchedCheckoutCandidatePaths,
            branch: branch,
            head: head
        )
    }

    static func executionWorktreeSelection(from worktree: GitWorktreeDescriptor) -> AgentExecutionWorktreeSelection {
        let fallbackLabel = worktree.name ?? worktree.branch ?? (worktree.isMain ? "main" : nil)
        let identity = GlobalSettingsStore.shared.resolvedWorktreeVisualIdentity(
            repositoryID: worktree.repository.repositoryID,
            worktreeID: worktree.worktreeID,
            fallbackLabel: fallbackLabel
        )
        return AgentExecutionWorktreeSelection(
            repositoryID: worktree.repository.repositoryID,
            repoKey: worktree.repository.repoKey,
            worktreeID: worktree.worktreeID,
            path: worktree.path,
            name: worktree.name,
            branch: worktree.branch,
            head: worktree.head,
            isDetached: worktree.isDetached,
            label: identity.label ?? fallbackLabel ?? URL(fileURLWithPath: worktree.path).lastPathComponent,
            colorHex: identity.colorHex,
            isLocked: worktree.isLocked,
            lockReason: worktree.lockReason,
            isPrunable: worktree.isPrunable,
            prunableReason: worktree.prunableReason
        )
    }

    static func dedupedExecutionWorktreeSelections(
        _ selections: [AgentExecutionWorktreeSelection]
    ) -> [AgentExecutionWorktreeSelection] {
        let identityDeduped = dedupeExecutionWorktrees(selections) { selection in
            "\(selection.repositoryID)::\(selection.worktreeID)"
        }
        return dedupeExecutionWorktrees(identityDeduped) { selection in
            "\(selection.repositoryID)::\(CheckoutPathIdentity.canonicalPathOrOriginal(selection.path))"
        }
    }

    private static func dedupeExecutionWorktrees(
        _ selections: [AgentExecutionWorktreeSelection],
        key: (AgentExecutionWorktreeSelection) -> String
    ) -> [AgentExecutionWorktreeSelection] {
        var representatives: [String: AgentExecutionWorktreeSelection] = [:]
        for selection in selections {
            let dedupeKey = key(selection)
            guard let existing = representatives[dedupeKey] else {
                representatives[dedupeKey] = selection
                continue
            }
            representatives[dedupeKey] = preferredExecutionWorktreeRepresentative(existing, selection)
        }
        return Array(representatives.values)
    }

    private static func preferredExecutionWorktreeRepresentative(
        _ lhs: AgentExecutionWorktreeSelection,
        _ rhs: AgentExecutionWorktreeSelection
    ) -> AgentExecutionWorktreeSelection {
        let lhsRank = executionWorktreeRepresentativeRank(lhs)
        let rhsRank = executionWorktreeRepresentativeRank(rhs)
        if lhsRank.prunable != rhsRank.prunable {
            return lhsRank.prunable < rhsRank.prunable ? lhs : rhs
        }
        if lhsRank.hasBranchOrHead != rhsRank.hasBranchOrHead {
            return lhsRank.hasBranchOrHead < rhsRank.hasBranchOrHead ? lhs : rhs
        }
        if lhsRank.hasName != rhsRank.hasName {
            return lhsRank.hasName < rhsRank.hasName ? lhs : rhs
        }
        return CheckoutPathIdentity.canonicalPathOrOriginal(lhs.path) <= CheckoutPathIdentity.canonicalPathOrOriginal(rhs.path) ? lhs : rhs
    }

    private static func executionWorktreeRepresentativeRank(
        _ selection: AgentExecutionWorktreeSelection
    ) -> (prunable: Int, hasBranchOrHead: Int, hasName: Int) {
        (
            prunable: selection.isPrunable ? 1 : 0,
            hasBranchOrHead: (selection.branch != nil || selection.head != nil) ? 0 : 1,
            hasName: selection.name == nil ? 1 : 0
        )
    }
}
