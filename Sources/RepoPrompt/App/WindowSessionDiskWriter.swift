import Foundation
import os
import RepoPromptShared

actor WindowSessionDiskWriter {
    private let fileURL: URL
    private var pendingTask: Task<Void, Never>?
    private var writeGeneration: UInt64 = 0
    private let sealed = OSAllocatedUnfairLock(initialState: false)
    private var finalized = false

    /// Fence queued work synchronously; disk I/O remains serialized on this actor.
    nonisolated func seal() {
        sealed.withLock { $0 = true }
    }

    func finish(_ snapshot: WindowSessionSnapshot?) {
        guard !finalized else { return }
        seal()
        finalized = true
        pendingTask?.cancel()
        pendingTask = nil
        if let snapshot { writeToDisk(snapshot) }
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func scheduleWrite(_ snapshot: WindowSessionSnapshot) {
        guard !sealed.withLock({ $0 }) else { return }
        pendingTask?.cancel()
        writeGeneration += 1
        let generation = writeGeneration
        pendingTask = Task { [self, snapshot, generation] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await performScheduledWrite(snapshot, generation: generation)
        }
    }

    func writeImmediately(_ snapshot: WindowSessionSnapshot) {
        guard !sealed.withLock({ $0 }) else { return }
        pendingTask?.cancel()
        pendingTask = nil
        writeGeneration += 1
        writeToDisk(snapshot)
    }

    private func performScheduledWrite(_ snapshot: WindowSessionSnapshot, generation: UInt64) {
        guard generation == writeGeneration, !sealed.withLock({ $0 }) else { return }
        pendingTask = nil
        writeToDisk(snapshot)
    }

    private func writeToDisk(_ snapshot: WindowSessionSnapshot) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to write window session snapshot: \(error)")
        }
    }

    private struct VersionProbe: Decodable {
        let version: Int
    }

    func loadResult() -> WindowSessionLoadResult {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=missing duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return .missing
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            if let probe = try? decoder.decode(VersionProbe.self, from: data),
               probe.version > WindowSessionSnapshotBuilder.currentVersion
            {
                #if DEBUG
                    if let startMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.sessionDiskLoad status=unsupportedVersion version=\(probe.version) maxSupported=\(WindowSessionSnapshotBuilder.currentVersion) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                        )
                    }
                #endif
                return .unsupportedVersion(probe.version)
            }
            let snapshot = try decoder.decode(WindowSessionSnapshot.self, from: data)
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=success version=\(snapshot.version) entries=\(snapshot.windows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return .loaded(snapshot)
        } catch {
            let backupURL = moveAsideUnreadableSessionFile()
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=unreadable backedUp=\(backupURL != nil) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path) error=\(String(describing: error))"
                    )
                }
            #endif
            return .unreadable(backupURL: backupURL)
        }
    }

    func load() -> WindowSessionSnapshot? {
        loadResult().snapshot
    }

    private func moveAsideUnreadableSessionFile() -> URL? {
        let timestamp = Int(Date().timeIntervalSince1970)
        let directory = fileURL.deletingLastPathComponent()
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let backupURL = directory.appendingPathComponent("\(baseName).corrupt-\(timestamp)-\(UUID().uuidString.prefix(8))\(suffix)")
        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try AppProfileLocations.current.validateMetadataFile(backupURL)
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            print("Failed to move aside unreadable window session snapshot: \(error)")
            return nil
        }
    }
}
