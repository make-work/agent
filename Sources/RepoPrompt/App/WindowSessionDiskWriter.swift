import Foundation
import os
import RepoPromptShared

enum WindowSessionLaunchMigration {
    case normal
    case firstInspection(acknowledge: @Sendable () -> Bool)
    case protectedChooser

    var isProtectedChooser: Bool {
        if case .protectedChooser = self { true } else { false }
    }

    var firstInspectionAcknowledge: (@Sendable () -> Bool)? {
        if case let .firstInspection(acknowledge) = self { acknowledge } else { nil }
    }
}

actor WindowSessionDiskWriter {
    private static let rpceCompatibleVersion = 5
    private static let rpceDowngradeSourceVersion = 6

    private let fileURL: URL
    private let readBytes: @Sendable (URL) throws -> Data
    private var pendingTask: Task<Void, Never>?
    private var writeGeneration: UInt64 = 0
    private var lastImmediateSequence: UInt64 = 0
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

    init(
        fileURL: URL,
        readBytes: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.fileURL = fileURL
        self.readBytes = readBytes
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

    func writeImmediately(_ snapshot: WindowSessionSnapshot, orderingSequence: UInt64? = nil) {
        guard !sealed.withLock({ $0 }) else { return }
        if let orderingSequence {
            guard orderingSequence >= lastImmediateSequence else { return }
            lastImmediateSequence = orderingSequence
        }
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

    private static func encodedSnapshot(for snapshot: WindowSessionSnapshot) -> WindowSessionSnapshot {
        // Pin v5 compatibility downgrade strictly to schema version 6 so future formats (v7+)
        // are never mislabeled v5 even if `currentVersion` advances later.
        guard snapshot.version == rpceDowngradeSourceVersion else {
            return snapshot
        }
        var compatible = snapshot
        compatible.version = rpceCompatibleVersion
        return compatible
    }

    private func writeToDisk(_ snapshot: WindowSessionSnapshot) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(Self.encodedSnapshot(for: snapshot))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to write window session snapshot: \(error)")
        }
    }

    private struct VersionProbe: Decodable {
        let version: Int
    }

    private static func isConfirmedMissing(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
        {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isConfirmedMissing(underlying)
        }
        return false
    }

    func loadResult(quarantineUnreadable: Bool = true) -> WindowSessionLoadResult {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #else
            let startMS: Double? = nil
        #endif
        let data: Data
        do {
            data = try readBytes(fileURL)
        } catch {
            if Self.isConfirmedMissing(error) {
                #if DEBUG
                    if let startMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.sessionDiskLoad status=missing duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                        )
                    }
                #endif
                return .missing
            }
            return handleUnreadable(error, kind: .readFailure, quarantine: quarantineUnreadable, startMS: startMS)
        }

        do {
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
            return handleUnreadable(error, kind: .decodeFailure, quarantine: quarantineUnreadable, startMS: startMS)
        }
    }

    private func handleUnreadable(
        _ error: Error,
        kind: WindowSessionLoadResult.UnreadableKind,
        quarantine: Bool,
        startMS: Double?
    ) -> WindowSessionLoadResult {
        let backupURL = quarantine ? moveAsideUnreadableSessionFile() : nil
        #if DEBUG
            if let startMS {
                WorkspaceRestorePerfLog.log(
                    "restore.sessionDiskLoad status=unreadable backedUp=\(backupURL != nil) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path) error=\(String(describing: error))"
                )
            }
        #endif
        return .unreadable(backupURL: backupURL, kind: kind)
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
