import Foundation
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// App defaults preserve the existing actors, filesystem hooks, and shared helper identities.
extension WorkspaceFileContextHost {
    static func app(ignoreRulesManager: IgnoreRulesManager = .shared) -> Self {
        FileSystemAppIntegration.installHooks()
        VCSAppIntegration.installHooks()
        return Self(
            rootReusableSnapshotCoordinator: .shared,
            rootMaterializationHintEvaluator: .shared,
            rootSeedPlanner: .shared,
            workspaceStateAuthority: .shared,
            worktreeSeedGitService: GitService(),
            fileSystemFactory: WorkspaceFileSystemServiceFactory { path, repo, cursor, symlinks, hierarchical in
                try await FileSystemService(
                    path: path,
                    respectRepoIgnore: repo,
                    respectCursorignore: cursor,
                    skipSymlinks: symlinks,
                    enableHierarchicalIgnores: hierarchical,
                    ignoreRulesManager: ignoreRulesManager
                )
            }
        )
    }
}

extension WorkspaceRootMaterializationHintEvaluator {
    static let shared = WorkspaceRootMaterializationHintEvaluator()

    init(gitService: GitService = GitService(), authority: GitWorkspaceStateAuthority = .shared) {
        self.init(gitService: gitService as any WorkspaceGitClient, authority: authority)
    }
}

extension WorkspaceRootReusableSnapshotCoordinator {
    static let shared = WorkspaceRootReusableSnapshotCoordinator()

    init(gitService: GitService = GitService(), authority: GitWorkspaceStateAuthority = .shared) {
        self.init(gitService: gitService as any WorkspaceGitClient, authority: authority)
    }
}

extension WorkspaceRootSeedPlanner {
    static let shared = WorkspaceRootSeedPlanner()

    init(
        gitService: GitService = GitService(),
        authority: GitWorkspaceStateAuthority = .shared,
        flightCoordinator: WorkspaceRootTargetEvidenceCoordinator = .shared,
        namespaceResourcePolicy: WorkspaceRootNamespaceManifestResourcePolicy = .default,
        evidenceResourcePolicy: GitTargetEvidenceResourcePolicy = .default,
        planResourcePolicy: WorkspaceRootTargetSeedPlanResourcePolicy = .default
    ) {
        self.init(
            gitService: gitService as any WorkspaceGitClient,
            authority: authority,
            flightCoordinator: flightCoordinator,
            namespaceResourcePolicy: namespaceResourcePolicy,
            evidenceResourcePolicy: evidenceResourcePolicy,
            planResourcePolicy: planResourcePolicy
        )
    }
}

extension WorkspaceFileContextStore {
    #if DEBUG
        init(
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            debugNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            enableCatalogShardShadowValidation: Bool = true,
            pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy = .production,
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            self.init(
                host: .app(),
                searchLaneConfiguration: searchLaneConfiguration,
                debugNowNanoseconds: debugNowNanoseconds,
                unloadTerminationPolicy: unloadTerminationPolicy,
                startupFeatureFlags: startupFeatureFlags,
                enableCatalogShardShadowValidation: enableCatalogShardShadowValidation,
                pathSearchCompactionPolicyForTesting: pathSearchCompactionPolicyForTesting,
                restorePerfRecorder: restorePerfRecorder,
                perfRecorder: perfRecorder
            )
        }
    #else
        init(
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            self.init(
                host: .app(),
                searchLaneConfiguration: searchLaneConfiguration,
                unloadTerminationPolicy: unloadTerminationPolicy,
                startupFeatureFlags: startupFeatureFlags,
                restorePerfRecorder: restorePerfRecorder,
                perfRecorder: perfRecorder
            )
        }
    #endif
}
