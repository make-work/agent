import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceCatalogShardRetentionAndReuseTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    func testZeroMutationAndByteIdenticalEventsReuseFullRootShardBuffers() async throws {
        let rootURL = try makeRootDirectory(name: "ZeroMutationReuse")
        try write("struct Alpha {}", to: rootURL.appendingPathComponent("Sources/Alpha.swift"))
        try write("struct Beta {}", to: rootURL.appendingPathComponent("Sources/Beta.swift"))
        try write("notes", to: rootURL.appendingPathComponent("README.md"))

        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: rootURL.path)
        _ = await store.searchCatalogSnapshot(
            rootScope: .visibleWorkspace,
            requirement: .recordsAndPathIndexes
        )

        let beforeRaw = await store.debugShardBufferAddresses(rootID: root.id)
        let before = try XCTUnwrap(beforeRaw)
        let initialGeneration = await store.debugAppliedIndexGeneration(rootID: root.id)
        let lifetimeIDRaw = await store.debugRootLifetimeID(rootID: root.id)
        let lifetimeID = try XCTUnwrap(lifetimeIDRaw)

        // 1) Completely empty applied-index event (all 8 mutation arrays empty).
        let emptyGen = initialGeneration + 1
        await store.debugSetAppliedIndexGeneration(emptyGen, rootID: root.id)
        await store.applyAppliedIndexEventToRootCatalogShardForTesting(
            WorkspaceAppliedIndexBatchEvent(
                rootID: root.id,
                rootPath: root.standardizedFullPath,
                generation: emptyGen,
                rootLifetimeID: lifetimeID
            )
        )
        let afterEmptyRaw = await store.debugShardBufferAddresses(rootID: root.id)
        let afterEmpty = try XCTUnwrap(afterEmptyRaw)
        XCTAssertNotEqual(afterEmpty.shardIdentity, before.shardIdentity)
        XCTAssertEqual(afterEmpty.filesBase, before.filesBase, "Empty event must reuse files buffer via COW")
        XCTAssertEqual(afterEmpty.foldersBase, before.foldersBase, "Empty event must reuse folders buffer via COW")
        XCTAssertEqual(afterEmpty.entriesBase, before.entriesBase, "Empty event must reuse entries buffer via COW")
        XCTAssertEqual(afterEmpty.appliedIndexGeneration, emptyGen)

        // 2) Byte-identical upserted file (logicalMutationCount == 0 after byte-identical filtering).
        let existingFileRaw = await store.debugFirstFileRecord(rootID: root.id)
        let existingFile = try XCTUnwrap(existingFileRaw)
        let byteIdenticalGen = emptyGen + 1
        await store.debugSetAppliedIndexGeneration(byteIdenticalGen, rootID: root.id)
        await store.advanceRootCatalogTopologyGenerationForTesting(rootID: root.id)
        let byteIdenticalEvent = WorkspaceAppliedIndexBatchEvent(
            rootID: root.id,
            rootPath: root.standardizedFullPath,
            generation: byteIdenticalGen,
            rootLifetimeID: lifetimeID,
            upsertedFiles: [existingFile]
        )
        let fileBufferMaterializations = await store.debugPatchFileBufferMaterializations(event: byteIdenticalEvent)
        XCTAssertEqual(fileBufferMaterializations, 0, "A byte-identical batch needs no temporary full-root file buffer")
        await store.applyAppliedIndexEventToRootCatalogShardForTesting(byteIdenticalEvent)
        let afterByteIdenticalRaw = await store.debugShardBufferAddresses(rootID: root.id)
        let afterByteIdentical = try XCTUnwrap(afterByteIdenticalRaw)
        XCTAssertNotEqual(afterByteIdentical.shardIdentity, afterEmpty.shardIdentity)
        XCTAssertEqual(
            afterByteIdentical.filesBase,
            before.filesBase,
            "Byte-identical event must reuse files buffer via COW"
        )
        XCTAssertEqual(
            afterByteIdentical.foldersBase,
            before.foldersBase,
            "Byte-identical event must reuse folders buffer via COW"
        )
        XCTAssertEqual(
            afterByteIdentical.entriesBase,
            before.entriesBase,
            "Byte-identical event must reuse entries buffer via COW"
        )
        XCTAssertEqual(afterByteIdentical.appliedIndexGeneration, byteIdenticalGen)
    }

    func testRetentionCappedRootDoesNotForceUncachedRebuildOfHealthySiblingRoot() async throws {
        let rootAURL = try makeRootDirectory(name: "CappedRootA")
        let rootBURL = try makeRootDirectory(name: "HealthyRootB")
        try write("struct A {}", to: rootAURL.appendingPathComponent("A.swift"))
        try write("struct B {}", to: rootBURL.appendingPathComponent("B.swift"))

        let store = WorkspaceFileContextStore()
        let rootA = try await store.loadRoot(path: rootAURL.path)
        let rootB = try await store.loadRoot(path: rootBURL.path)

        // Publish initial shards for both roots.
        _ = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)
        let healthyRootBShardBeforeRaw = await store.debugShardBufferAddresses(rootID: rootB.id)
        let healthyRootBShardBefore = try XCTUnwrap(healthyRootBShardBeforeRaw)

        // Pin 8 live generations of Root A so Root A hits the retention cap, then advance Root A's generation.
        var pinnedSnapshots: [WorkspaceSearchCatalogSnapshot] = []
        for index in 0 ..< WorkspaceFileContextStore.maxLiveRootCatalogShardGenerationsPerRoot {
            _ = try await store.createFile(
                rootID: rootA.id,
                relativePath: "Extra\(index).swift",
                content: "let x = \(index)"
            )
            await pinnedSnapshots.append(
                store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)
            )
        }
        // Make Root A's next update cross the 8-live-shard retention boundary.
        _ = try await store.createFile(rootID: rootA.id, relativePath: "OverCap.swift", content: "let over = 1")
        let snapshotUnderCap = await store.searchCatalogSnapshot(
            rootScope: .visibleWorkspace,
            requirement: .recordsOnly
        )

        // Keep pins alive until after the snapshot check.
        withExtendedLifetime(pinnedSnapshots) {
            XCTAssertTrue(snapshotUnderCap.files.contains { $0.rootID == rootA.id && $0.name == "OverCap.swift" })
            XCTAssertTrue(snapshotUnderCap.files.contains { $0.rootID == rootB.id && $0.name == "B.swift" })
            XCTAssertEqual(
                snapshotUnderCap.leasedShardIdentitiesForTesting,
                [healthyRootBShardBefore.shardIdentity],
                "Uncached fallback snapshots must lease only published shards"
            )
        }

        let healthyRootBShardAfterRaw = await store.debugShardBufferAddresses(rootID: rootB.id)
        let healthyRootBShardAfter = try XCTUnwrap(healthyRootBShardAfterRaw)
        XCTAssertEqual(
            healthyRootBShardAfter.shardIdentity,
            healthyRootBShardBefore.shardIdentity,
            "Healthy unchanged sibling Root B must reuse its published shard when Root A hits retention cap"
        )
        XCTAssertEqual(
            healthyRootBShardAfter.filesBase,
            healthyRootBShardBefore.filesBase,
            "Healthy sibling Root B must not reallocate its files array"
        )
        let cachedCount = await store.searchCatalogSnapshotCacheCountForTesting()
        XCTAssertEqual(cachedCount, 0, "Partially ephemeral snapshot must not be cached while a root is capped")
    }

    func testShardPromotionReusesFileAndEntryBuffers() async throws {
        let rootURL = try makeRootDirectory(name: "PromotionReuse")
        try write("struct One {}", to: rootURL.appendingPathComponent("One.swift"))
        try write("struct Two {}", to: rootURL.appendingPathComponent("Two.swift"))

        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: rootURL.path)

        _ = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)
        let recordsOnlyRaw = await store.debugShardBufferAddresses(rootID: root.id)
        let recordsOnly = try XCTUnwrap(recordsOnlyRaw)
        XCTAssertFalse(recordsOnly.hasPathSearchIndex)

        _ = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsAndPathIndexes)
        let promotedRaw = await store.debugShardBufferAddresses(rootID: root.id)
        let promoted = try XCTUnwrap(promotedRaw)
        XCTAssertTrue(promoted.hasPathSearchIndex)
        XCTAssertEqual(promoted.filesBase, recordsOnly.filesBase)
        XCTAssertEqual(promoted.entriesBase, recordsOnly.entriesBase)
    }

    func testUnloadCleansWeakRefsAndSessionGenerationCacheIsBounded() async throws {
        let rootURL = try makeRootDirectory(name: "UnloadAndSessionCap")
        try write("let a = 1", to: rootURL.appendingPathComponent("A.swift"))

        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: rootURL.path)
        _ = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)

        let weakRefsBeforeUnload = await store.debugHasWeakShardEntry(rootID: root.id)
        XCTAssertTrue(weakRefsBeforeUnload)

        let cachedScope = WorkspaceLookupRootScope.sessionBoundWorkspace(
            canonicalRootPaths: [root.standardizedFullPath],
            physicalRootPaths: [root.standardizedFullPath]
        )
        let cachedSnapshot = await store.searchCatalogSnapshot(rootScope: cachedScope, requirement: .recordsOnly)
        XCTAssertEqual(cachedSnapshot.files.map(\.name), ["A.swift"])

        for index in 0 ..< (WorkspaceFileContextStore.maxCachedSessionCatalogGenerationStates + 10) {
            let scope = WorkspaceLookupRootScope.sessionBoundWorkspace(
                canonicalRootPaths: ["/logical/session-\(index)"],
                physicalRootPaths: [root.standardizedFullPath]
            )
            _ = await store.debugScopedSnapshotGeneration(scope: scope)
        }
        let sessionStateCount = await store.debugSessionCatalogGenerationStateCount()
        XCTAssertLessThanOrEqual(
            sessionStateCount,
            WorkspaceFileContextStore.maxCachedSessionCatalogGenerationStates,
            "sessionCatalogGenerationStatesByScope must stay bounded under churn"
        )

        let evictedGeneration = await store.sessionCatalogGenerationForTesting(scope: cachedScope)
        XCTAssertNil(evictedGeneration, "The generation entry must be eligible for LRU eviction")
        let restoredGeneration = await store.catalogGeneration(rootScope: cachedScope)
        let rereadSnapshot = await store.searchCatalogSnapshot(rootScope: cachedScope, requirement: .recordsOnly)
        XCTAssertEqual(restoredGeneration, cachedSnapshot.generation)
        XCTAssertEqual(rereadSnapshot.generation, restoredGeneration)

        await store.unloadRoot(id: root.id)
        let weakRefsAfterUnload = await store.debugHasWeakShardEntry(rootID: root.id)
        XCTAssertFalse(weakRefsAfterUnload, "unloadRoot must clear rootCatalogShardWeakReferencesByRootID")
        let sessionStateCountAfterUnload = await store.debugSessionCatalogGenerationStateCount()
        XCTAssertEqual(
            sessionStateCountAfterUnload,
            0,
            "unloadRoot must prune sessionCatalogGenerationStates referencing the unloaded root"
        )
    }

    func testStoreBackedWorkspaceSearchDoesNotMaterializePathIndexes() async throws {
        let rootURL = try makeRootDirectory(name: "SearchRecordsOnly")
        try write("let needleToken = 42\n", to: rootURL.appendingPathComponent("Needle.swift"))

        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: rootURL.path)

        for mode in [SearchMode.content, .auto, .both, .path] {
            let results = try await StoreBackedWorkspaceSearch.search(
                pattern: "needleToken",
                mode: mode,
                rootScope: .visibleWorkspace,
                store: store,
                workspaceManager: nil
            )
            if mode == .content || mode == .auto || mode == .both {
                XCTAssertFalse((results.matches ?? []).isEmpty, "Expected match in mode \(mode)")
            }
            let shardInfoRaw = await store.debugShardBufferAddresses(rootID: root.id)
            let shardInfo = try XCTUnwrap(shardInfoRaw)
            XCTAssertFalse(
                shardInfo.hasPathSearchIndex,
                "StoreBackedWorkspaceSearch(mode: \(mode)) must not materialize unused rootPathIndexes"
            )
        }
    }

    // MARK: - Helpers

    private func makeRootDirectory(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogShardReuse-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private func write(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: url)
    }
}

private struct DebugShardBufferAddresses {
    let shardIdentity: ObjectIdentifier
    let filesBase: UInt
    let foldersBase: UInt
    let entriesBase: UInt
    let hasPathSearchIndex: Bool
    let appliedIndexGeneration: UInt64
}

private extension WorkspaceFileContextStore {
    func debugShardBufferAddresses(rootID: UUID) -> DebugShardBufferAddresses? {
        guard let shard = publishedRootCatalogShardsByRootID[rootID] else { return nil }
        let filesBase = shard.files.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let foldersBase = shard.folders.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let entriesBase = shard.entries.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        return DebugShardBufferAddresses(
            shardIdentity: ObjectIdentifier(shard),
            filesBase: filesBase,
            foldersBase: foldersBase,
            entriesBase: entriesBase,
            hasPathSearchIndex: shard.pathSearchIndex != nil,
            appliedIndexGeneration: shard.appliedIndexGeneration
        )
    }

    func debugAppliedIndexGeneration(rootID: UUID) -> UInt64 {
        appliedIndexGenerationsByRootID[rootID] ?? 0
    }

    func debugSetAppliedIndexGeneration(_ generation: UInt64, rootID: UUID) {
        appliedIndexGenerationsByRootID[rootID] = generation
    }

    func debugRootLifetimeID(rootID: UUID) -> UUID? {
        rootStatesByID[rootID]?.lifetimeID
    }

    func debugPatchFileBufferMaterializations(event: WorkspaceAppliedIndexBatchEvent) -> Int? {
        guard let shard = publishedRootCatalogShardsByRootID[event.rootID] else { return nil }
        return buildRootCatalogShardPatch(event: event, previousShard: shard)?.work.fileBufferMaterializations
    }

    func debugFirstFileRecord(rootID: UUID) -> WorkspaceFileRecord? {
        publishedRootCatalogShardsByRootID[rootID]?.files.first
    }

    func debugHasWeakShardEntry(rootID: UUID) -> Bool {
        rootCatalogShardWeakReferencesByRootID[rootID] != nil
    }

    func debugScopedSnapshotGeneration(scope: WorkspaceLookupRootScope) -> UInt64 {
        scopedSnapshotGeneration(scope: scope)
    }

    func debugSessionCatalogGenerationStateCount() -> Int {
        sessionCatalogGenerationStatesByScope.count
    }
}
