import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

#if DEBUG
    final class GitWorkspaceMetadataFDReleaseTests: XCTestCase {
        func testFinalViewportCloseReleasesGitDirectoryFDsWhilePreservingImmutableSnapshotAndSharedOwners() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/App.swift": "struct App {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)

            let authority = GitWorkspaceStateAuthority()
            let monitor = await authority.metadataMonitorForTesting()
            let store = makeGitStore(authority: authority)

            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

            let viewportA = DomainWorkspaceViewportID.window(101)
            let viewportB = DomainWorkspaceViewportID.window(102)

            let handoffA = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(handoffA, attached: true, detachIfUnowned: true, viewportID: viewportA)

            let admission = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: handoffA.root.id,
                expectedStandardizedPath: handoffA.root.standardizedFullPath
            )
            guard case .admitted = admission else {
                return XCTFail("Expected reusable snapshot admission to succeed, got \(admission)")
            }

            let openAfterLoad = Self.openDirectoryFDCount(matching: gitDirIdentities)
            XCTAssertGreaterThan(openAfterLoad, 0, "Active Git root should hold .git directory descriptors")
            let loadedAuthoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(loadedAuthoritySnapshot.reusableSnapshotCount, 1)
            XCTAssertEqual(loadedAuthoritySnapshot.reusableSnapshotAliasCount, 1)

            // Attach a second window viewport and a headless read retention to verify shared ownership.
            let handoffB = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(handoffB, attached: true, detachIfUnowned: true, viewportID: viewportB)
            let headlessRetention = try await store.retainRoots(ids: [handoffA.root.id])

            // Closing window A must preserve window B, the headless retention, and the alias.
            await store.detachAllRootPresentations(viewportID: viewportA)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let afterWindowASnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(afterWindowASnapshot.reusableSnapshotAliasCount, 1)

            // Closing window B while the headless retention is active must keep the root and observation alive.
            await store.detachAllRootPresentations(viewportID: viewportB)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let afterWindowBSnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(afterWindowBSnapshot.reusableSnapshotAliasCount, 1)

            // Releasing the final owner (headless retention) unloads the root and must release
            // both the ordinary observation and idle alias coverage, closing all .git DIR FDs.
            await store.releaseRootRetention(headlessRetention)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let unloadedMonitorSnapshot = await monitor.snapshotForTesting()
            XCTAssertEqual(unloadedMonitorSnapshot.sourceCount, 0)
            XCTAssertEqual(unloadedMonitorSnapshot.retainTokenCount, 0)
            let unloadedAuthoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(unloadedAuthoritySnapshot.reusableSnapshotAliasCount, 0)
            XCTAssertEqual(
                unloadedAuthoritySnapshot.reusableSnapshotCount,
                1,
                "Immutable reusable snapshot must stay cached after idle alias coverage releases"
            )

            // Reopening the repo must succeed cleanly and find the preserved immutable snapshot.
            let reopenHandoff = try await store.loadRootForPresentation(
                path: repo.path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
            await store.settleRootPresentation(reopenHandoff, attached: true, detachIfUnowned: true, viewportID: viewportA)
            XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let gitService = GitService(workspaceStateAuthority: authority)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await gitService.workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            let reused = await authority.reusableSnapshot(compatibleWith: captured.snapshot)
            XCTAssertNotNil(reused)

            await store.detachAllRootPresentations(viewportID: viewportA)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
        }

        func testCoverageLapsePreventsStaleLeasesAndSynchronousFencesOnReopenWhilePreservingPrefixCache() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/Feature.swift": "struct Feature {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let captured = try await GitService(workspaceStateAuthority: GitWorkspaceStateAuthority())
                .workspaceAuthoritySnapshot(in: layout, prefix: prefix, cacheMode: .bypassReadAndAdmission)

            for preservePrefixCache in [false, true] {
                let authority = GitWorkspaceStateAuthority()

                let ownerToken = try await authority.retainMetadataObservation(for: layout)
                XCTAssertGreaterThan(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)

                let scopeKey = GitWorkspaceAuthorityScopeKey(
                    repositoryKey: repositoryKey,
                    repositoryRelativeRootPrefix: prefix
                )
                let initialLease = try await authority.install(captured.snapshot)
                let staleFence = GitWorkspacePendingInitializationAuthorityFence(
                    snapshot: captured.snapshot,
                    lease: initialLease,
                    metadataObservationToken: ownerToken,
                    acceptedMetadataWatermark: initialLease.acceptedMetadataWatermark,
                    targetLayout: layout,
                    repositoryRelativeRootPrefix: prefix,
                    additionalAuthorityPaths: [],
                    revalidationUsed: false
                )

                // Populate a prefix-control cache entry when testing prefix preservation.
                let footer = GitPrefixControlEvidenceManifestFooter(
                    recordCount: 0,
                    recordPayloadByteCount: 0,
                    pathPayloadByteCount: 0,
                    ignoreControlDigest: Data(repeating: 0x11, count: 32),
                    attributeControlDigest: Data(repeating: 0x22, count: 32),
                    artifactDigest: Data(repeating: 0x33, count: 32)
                )
                if preservePrefixCache {
                    _ = try await authority.prefixControlEvidence(
                        in: layout,
                        prefix: prefix,
                        cacheMode: .automatic
                    ) { footer }
                    let snapshot = await authority.snapshotForTesting()
                    XCTAssertEqual(snapshot.prefixControlCacheEntryCount, 1)
                }

                XCTAssertTrue(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNotNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })

                // Begin a second collection before the lapse; it must not install after reopen.
                let preLapseCaptureToken: GitWorkspaceAuthorityCaptureToken
                switch await authority.beginCollection(scopeKey: scopeKey) {
                case let .success(token): preLapseCaptureToken = token
                case let .failure(reason): return XCTFail("Unexpected pre-lapse beginCollection failure: \(reason)")
                }

                // Release the only real full-coverage owner -> coverage lapses and .git DIR FDs close.
                await authority.releaseMetadataObservation(ownerToken)
                XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
                XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })

                let currentLeaseAfterLapse = await authority.currentLease(for: repositoryKey, prefix: prefix)
                if case .success = currentLeaseAfterLapse {
                    XCTFail("currentLease must not succeed after full-coverage lapse")
                }

                if preservePrefixCache {
                    let beforeHit = await authority.snapshotForTesting()
                    let cached = try await authority.prefixControlEvidence(
                        in: layout,
                        prefix: prefix,
                        cacheMode: .automatic
                    ) {
                        XCTFail("Prefix-control cache entry must survive idle full-coverage release")
                        return footer
                    }
                    XCTAssertEqual(cached, footer)
                    let afterHit = await authority.snapshotForTesting()
                    XCTAssertEqual(afterHit.prefixControlCacheHitCount, beforeHit.prefixControlCacheHitCount + 1)
                    XCTAssertEqual(afterHit.prefixControlPhysicalScanCount, beforeHit.prefixControlPhysicalScanCount)
                }

                // Reopen full-coverage observation: pre-lapse leases, fences, and collections must stay rejected.
                let reopenedToken = try await authority.retainMetadataObservation(for: layout)
                defer {
                    Task { await authority.releaseMetadataObservation(reopenedToken) }
                }
                let initialStillCurrent = await authority.isCurrent(initialLease)
                XCTAssertFalse(initialStillCurrent)
                XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
                if case .success = await authority.currentLease(for: repositoryKey, prefix: prefix) {
                    XCTFail("Reopening must not resurrect a pre-lapse currentLease")
                }
                if case .success = await authority.install(captured.snapshot, capturedUsing: preLapseCaptureToken) {
                    XCTFail("A collection started before a coverage lapse must not install after reopen")
                }

                // Fresh collection + install after reopen succeeds while pre-lapse evidence remains invalid.
                let freshCaptureToken: GitWorkspaceAuthorityCaptureToken
                switch await authority.beginCollection(scopeKey: scopeKey) {
                case let .success(token): freshCaptureToken = token
                case let .failure(reason): return XCTFail("Unexpected post-reopen beginCollection failure: \(reason)")
                }
                switch await authority.install(captured.snapshot, capturedUsing: freshCaptureToken) {
                case let .success(freshLease):
                    let freshIsCurrent = await authority.isCurrent(freshLease)
                    let oldIsCurrent = await authority.isCurrent(initialLease)
                    XCTAssertTrue(freshIsCurrent)
                    XCTAssertFalse(oldIsCurrent)
                    XCTAssertFalse(authority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(staleFence))
                    XCTAssertNil(authority.withPendingInitializationAuthorityPublicationPermit([staleFence]) { true })
                case let .failure(reason):
                    XCTFail("Expected fresh install after reopen to succeed, got \(reason)")
                }

                await authority.releaseMetadataObservation(reopenedToken)
                XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            }
        }

        func testInFlightReusableSnapshotAdmissionDefersIdleReleaseUntilCancelled() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            let repo = try fixture.makeRepository(
                named: "repo",
                files: ["Sources/Main.swift": "struct Main {}\n"]
            )
            let layout = try XCTUnwrap(GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repo))
            let gitDirIdentities = Self.directoryIdentities(for: layout)
            let authority = GitWorkspaceStateAuthority()
            let store = makeGitStore(authority: authority)
            let loaded = try await store.loadRoot(path: repo.path)

            // Admit once to obtain a valid immutable snapshot for this repo.
            let initialAdmission = try await store.admitReusableSnapshotForLoadedRoot(
                rootID: loaded.id,
                expectedStandardizedPath: loaded.standardizedFullPath
            )
            guard case .admitted = initialAdmission else {
                return XCTFail("Expected initial admission to succeed, got \(initialAdmission)")
            }
            let repositoryKey = GitWorkspaceAuthorityRepositoryKey(layout: layout)
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let lease: GitWorkspaceAuthorityLease
            switch await authority.currentLease(for: repositoryKey, prefix: prefix) {
            case let .success(current): lease = current
            case let .failure(reason): return XCTFail("Expected current lease, got \(reason)")
            }
            let maybeSnapshot = await authority.currentReusableSnapshot(capturedUsing: lease)
            let snapshot = try XCTUnwrap(maybeSnapshot)

            // Start a prepared admission while the root is still loaded.
            let admissionToken = try await authority.retainMetadataObservation(for: layout)
            let maybePrepared = await authority.prepareReusableSnapshotAdmission(
                snapshot,
                capturedUsing: lease,
                observationToken: admissionToken
            )
            let prepared = try XCTUnwrap(maybePrepared)

            // Unload the root while the prepared admission is still in flight.
            await store.unloadRoot(id: loaded.id)
            XCTAssertGreaterThan(
                Self.openDirectoryFDCount(matching: gitDirIdentities),
                0,
                "In-flight admission must defer idle alias teardown until it settles"
            )

            // Cancelling the pending admission allows idle alias coverage to release immediately.
            await authority.cancelPreparedReusableSnapshotAdmission(prepared)
            XCTAssertEqual(Self.openDirectoryFDCount(matching: gitDirIdentities), 0)
            let authoritySnapshot = await authority.snapshotForTesting()
            XCTAssertEqual(authoritySnapshot.reusableSnapshotAliasCount, 0)
            XCTAssertEqual(authoritySnapshot.reusableSnapshotCount, 1)
        }

        private func makeGitStore(authority: GitWorkspaceStateAuthority) -> WorkspaceFileContextStore {
            let gitService = GitService(workspaceStateAuthority: authority)
            let ignoreRulesManager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { rootURL in
                    let canonical = rootURL.resolvingSymlinksInPath().standardizedFileURL
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: canonical) else {
                        return .nonGitRoot
                    }
                    let prefix = try GitRepositoryRelativeRootPrefix("")
                    _ = layout
                    return .gitRoot(repositoryRelativeRootPrefix: prefix)
                },
                repositoryRootValidator: { root in
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: root) else { return false }
                    return layout.workTreeRoot.resolvingSymlinksInPath().standardizedFileURL == root
                },
                repositoryExcludeURL: { root in
                    guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: root) else { return nil }
                    return layout.commonDir.appendingPathComponent("info/exclude")
                }
            )
            let host = WorkspaceFileContextHost(
                rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator(
                    gitService: gitService,
                    authority: authority
                ),
                rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator(
                    gitService: gitService,
                    authority: authority
                ),
                rootSeedPlanner: WorkspaceRootSeedPlanner(
                    gitService: gitService,
                    authority: authority
                ),
                workspaceStateAuthority: authority,
                worktreeSeedGitService: gitService,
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
            return WorkspaceFileContextStore(
                host: host,
                codemapRuntimeProvider: {
                    throw WorkspaceFileContextStoreTestSupportError.codemapRuntimeDisabledInNonGitTestHost
                },
                codemapGitEligibilityProbe: WorkspaceFileContextStoreTestSupport.makeNonGitEligibilityProbe(),
                codeMapsGloballyDisabled: true,
                codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
            )
        }

        private struct DirectoryIdentity: Hashable {
            let device: dev_t
            let inode: ino_t
        }

        private static func directoryIdentities(for layout: GitRepositoryLayout) -> Set<DirectoryIdentity> {
            let urls = [
                layout.gitDir,
                layout.gitDir.appendingPathComponent("info"),
                layout.commonDir,
                layout.commonDir.appendingPathComponent("info")
            ]
            var result = Set<DirectoryIdentity>()
            for url in urls {
                var info = Darwin.stat()
                if stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    result.insert(DirectoryIdentity(device: info.st_dev, inode: info.st_ino))
                }
            }
            return result
        }

        private static func openDirectoryFDCount(matching targetIdentities: Set<DirectoryIdentity>) -> Int {
            var limits = rlimit()
            let upperBound: Int32 = if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
                Int32(min(limits.rlim_cur, 16384))
            } else {
                4096
            }
            var count = 0
            for fd: Int32 in 0 ..< upperBound {
                var info = Darwin.stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
                if targetIdentities.contains(DirectoryIdentity(device: info.st_dev, inode: info.st_ino)) {
                    count += 1
                }
            }
            return count
        }
    }
#endif
