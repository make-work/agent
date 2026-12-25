import Foundation
import RepoPromptFileSystem
import RepoPromptPersistence
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext

enum WorkspaceFileContextStoreTestSupportError: Error {
    case unexpectedGitCall(String)
}

struct NonGitWorkspaceTestGitClient: WorkspaceGitClient {
    func isGitProcessError(_: Error) -> Bool {
        false
    }

    func retainRepositoryLayout(_: GitRepositoryLayout) async {}

    func releaseRepositoryLayout(workTreeRoot _: URL, expectedGitDirectory _: URL) async {}

    func findGitRoot(from _: URL) async throws -> URL? {
        nil
    }

    func gitRepositoryKind(at _: URL) async throws -> GitRepositoryKind {
        .nonGit
    }

    func generationFencedAuthoritySnapshot(
        layout _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspaceAuthoritySnapshot {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func pendingInitializationAuthorityFence(
        layout _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func releasePendingInitializationAuthorityFence(_: GitWorkspacePendingInitializationAuthorityFence) async {}

    func recapturePublishedInitializationAuthorityFence(
        replacing _: GitWorkspacePendingInitializationAuthorityFence
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func spoolLoadedRootTreeInventory(
        _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        resourcePolicy _: GitRawOutputSpoolResourcePolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitLoadedRootTreeInventorySpool {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func diffTrees(
        baseTreeOID _: GitObjectID,
        targetTreeOID _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        limits _: GitWorktreeInitializationLimits,
        priority _: GitProcessAdmissionPriority
    ) async throws -> [GitTreeDeltaRecord] {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func writeTreeDeltaEvidence(
        baseTreeOID _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetTreeDeltaEvidenceLease {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func writeIndexEvidence(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetIndexEvidenceLease {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func writeStatusEvidence(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        includeUntracked _: Bool,
        includeIgnored _: Bool,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetStatusEvidenceLease {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }

    func workspaceAuthoritySnapshot(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        priority _: GitProcessAdmissionPriority,
        cacheMode _: GitPrefixControlEvidenceCacheMode
    ) async throws -> (metadata: GitWorkspaceAuthorityMetadata, snapshot: GitWorkspaceAuthoritySnapshot) {
        throw WorkspaceFileContextStoreTestSupportError.unexpectedGitCall(#function)
    }
}

enum WorkspaceFileContextStoreTestSupport {
    static func makeNonGitIgnoreRulesManager() -> IgnoreRulesManager {
        IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
    }

    static func makeNonGitHost(
        ignoreRulesManager: IgnoreRulesManager = makeNonGitIgnoreRulesManager()
    ) -> WorkspaceFileContextHost {
        let gitClient = NonGitWorkspaceTestGitClient()
        let authority = GitWorkspaceStateAuthority()
        return WorkspaceFileContextHost(
            rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator(
                gitService: gitClient,
                authority: authority
            ),
            rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator(
                gitService: gitClient,
                authority: authority
            ),
            rootSeedPlanner: WorkspaceRootSeedPlanner(
                gitService: gitClient,
                authority: authority
            ),
            workspaceStateAuthority: authority,
            worktreeSeedGitService: gitClient,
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
