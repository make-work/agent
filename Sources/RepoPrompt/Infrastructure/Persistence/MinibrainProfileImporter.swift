import Darwin
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptShared

/// Copies a closed RepoPrompt CE profile into a new one. The whole copy is built and checked out of
/// sight, then renamed into place. RepoPrompt CE's files are only ever read.
struct MinibrainProfileImporter {
    /// Evidence and limits that tests replace.
    struct Environment {
        var processes: () throws -> [RunningProductScan.Process] = { try RunningProductScan.observe() }
        var applications: () -> [RunningProductScan.Application] = { [] }
        var fileFlags: (String, UInt32) -> UInt32 = { $1 }
        var availableBytes: (URL) throws -> Int64 = Self.availableBytes
        var preferences = MakeWorkDefaultsMigration.Store.live
        /// Runs as each step begins, before its own checks.
        var willBegin: (Step) throws -> Void = { _ in }

        private static func availableBytes(_ url: URL) throws -> Int64 {
            var status = statfs()
            guard statfs(url.path, &status) == 0 else { throw MinibrainSourceTree.Failure.unavailable(url.path, code: errno) }
            return Int64(clamping: status.f_bavail) * Int64(status.f_bsize)
        }
    }

    enum Step: Equatable { case inventory, database(String), files, file(Int), backupBatch, conversations, verification, publication }

    struct Progress: Equatable {
        let completedBytes: Int64
        let totalBytes: Int64
    }

    /// The whole profile must be free of other users while this exists, so callers pass their lease.
    let destination: AppProfileLocations
    let lease: DebugProfileAccessLease
    var environment = Environment()
    var control = MinibrainImportControl()

    // MARK: - Planning

    func plan(
        domain: String, confirmedFolders: Set<URL> = [], keepsExistingPreferences: Bool = false
    ) throws -> MinibrainImportPlanBuilder.Outcome {
        try Self.withoutDownloading {
            try environment.willBegin(.inventory)
            let source = try MinibrainImportSource(
                locations: MinibrainImportSource.locations(for: destination), domain: domain,
                preferences: MinibrainImportPreferences.read(domain, environment.preferences), confirmedFolders: confirmedFolders
            )
            try requireQuiet([source.locations.applicationSupportRoot, source.locations.savedPromptsRoot] + confirmedFolders)
            var builder = try MinibrainImportPlanBuilder(
                source: source, destination: destination,
                destinationPreferences: MinibrainImportPreferences.read(destination.preferencesDomain, environment.preferences),
                keepsExistingPreferences: keepsExistingPreferences, fileFlags: environment.fileFlags, checkCancellation: control.check
            )
            return try builder.build()
        }
    }

    // MARK: - Copying

    /// Publishes the profile in `pendingPreferences`. The caller finishes it with
    /// `MinibrainImportPreferences.finish`, which also completes one left behind by a crash.
    func run(
        _ plan: MinibrainImportPlan, willPublish: () throws -> Void = {}, progress: @escaping (Progress) -> Void = { _ in }
    ) throws -> MinibrainImportReport {
        try Self.withoutDownloading {
            let support = destination.applicationSupportRoot.deletingLastPathComponent()
            let available = try environment.availableBytes(support)
            guard available >= plan.requiredBytes else {
                throw MinibrainImportFailure.insufficientSpace(required: plan.requiredBytes, available: available)
            }
            let id = UUID()
            let transaction = try MinibrainProfileAdmission.makeTransactionDirectory(destination, id: id)
            var created = stat()
            guard lstat(transaction.path, &created) == 0 else {
                throw MinibrainSourceTree.Failure.unavailable(transaction.path, code: errno)
            }
            // Removes the stage on every path. After publication only scratch is left in it.
            defer { Self.remove(transaction, createdAs: created) }

            let stage = try Stage(transaction: transaction)
            let report = try fill(stage, plan, id: id, progress: progress)
            let receipt = MinibrainProfileReceipt(
                transactionID: id, kind: .imported, domain: destination.preferencesDomain, phase: .pendingPreferences,
                pendingPreferences: plan.pendingPreferences, chooserPending: true
            )
            try receipt.create(in: stage.payload)
            try stage.synchronize()

            try environment.willBegin(.publication)
            try requireUnchanged(plan)
            // Verifying a large source takes a while, and a writer may have started meanwhile.
            try requireQuiet(plan.trees.map(\.root))
            try lease.requireExclusive(over: destination)
            try control.beginPublishing()
            try willPublish()
            try MinibrainProfileAdmission.publish(stage.payload, to: destination.applicationSupportRoot)
            return report
        }
    }

    private func fill(
        _ stage: Stage, _ plan: MinibrainImportPlan, id: UUID, progress: (Progress) -> Void
    ) throws -> MinibrainImportReport {
        var report = MinibrainImportReport(transactionID: id, omissions: plan.omissions)
        var saved: (rows: [OverseerContinuityRow], deleted: Int) = ([], 0)
        var activity: [(observer: UUID, target: UUID, at: Date)] = []
        for database in plan.databases {
            try environment.willBegin(.database(database))
            try requireUnchanged(plan)
            let copy = try capture(database, plan, stage)
            switch database {
            case "Overseer/continuity.sqlite":
                saved = try OverseerContinuityStore(databaseURL: copy, profile: plan.source.locations.identity.overseerProfileName).linkRowsInPrivateCopy()
            default: activity = try AgentSessionLinkActivityRecorder.lastActivityInPrivateCopy(copy)
            }
        }

        try environment.willBegin(.files)
        let sessions = try copyFiles(plan, stage, &report, progress)
        try environment.willBegin(.conversations)
        try copyOracle(plan, stage, &report, sessions: Set(sessions.keys))
        try stage.write(MinibrainImportRecordTransform.workspaceIndex(plan.workspaces.map {
            ($0.id, $0.name, $0.isSystem, $0.isHidden)
        }), to: "Workspaces/" + DomainWorkspaceCapture.legacyIndexFileName)

        let links = MinibrainImportReport.links(rows: saved.rows, activity: activity, sessions: sessions)
        report.links = links.links
        let ignored = links.ignored + saved.deleted
        if ignored > 0 { report.omissions.append(.init(item: "\(ignored) links", reason: .deletedOrUnlinked)) }
        report.counts.workspaces = plan.workspaces.count
        report.counts.files = stage.written.count
        report.counts.bytes = plan.trees.reduce(0) { $0 + $1.bytesRead }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try stage.write(encoder.encode(report), to: MinibrainImportReport.fileName)

        try environment.willBegin(.verification)
        try stage.verify()
        try requireUnchanged(plan)
        return report
    }

    private func capture(_ database: String, _ plan: MinibrainImportPlan, _ stage: Stage) throws -> URL {
        let name = (database as NSString).lastPathComponent
        let scratch = stage.scratch.appendingPathComponent(name + "-capture", isDirectory: true)
        try MinibrainProfileAdmission.makePrivateDirectory(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = stage.scratch.appendingPathComponent(name)
        try MinibrainSQLiteSnapshot.capture(
            plan.state, database: database, format: name == "continuity.sqlite" ? .overseerContinuity : .linkActivity,
            scratch: scratch, output: output, checkCancellation: control.check, didStep: { try environment.willBegin(.backupBatch) }
        )
        return output
    }

    private func copyFiles(
        _ plan: MinibrainImportPlan, _ stage: Stage, _ report: inout MinibrainImportReport, _ progress: (Progress) -> Void
    ) throws -> [UUID: (workspaceID: UUID, name: String)] {
        let sourceName = plan.source.locations.identity.productDisplayName
        let blockedReason = "This conversation ran in a \(sourceName) folder that was not imported. Its history is kept here. "
            + "To continue, start a new chat and choose the folder it should run in."
        let attachments = try MinibrainImportAttachments(plan, state: destination.applicationSupportRoot)
        let mappings = plan.workspaces.map {
            ($0.fileURL.deletingLastPathComponent(), destination.workspaceRoot.appendingPathComponent($0.destinationName))
        } + [
            (plan.source.locations.applicationSupportRoot, destination.applicationSupportRoot),
            (plan.source.locations.savedPromptsRoot, destination.savedPromptsRoot)
        ]
        let transform = MinibrainImportRecordTransform(
            mappings: mappings.flatMap { source, target in MinibrainImportAttachments.spellings([source]).map { ($0, target) } },
            workspaceRoot: destination.workspaceRoot, attachments: attachments
        )
        let folders = ForeignFolders(plan.source.locations)
        let workspaceIDs = Set(plan.workspaces.map(\.id))
        var sessions: [UUID: (workspaceID: UUID, name: String)] = [:]
        var lostFolders = Set<Int>()
        let total = plan.files.reduce(Int64(0)) { $0 + $1.bytes }
        var completed: Int64 = 0

        // The planner lists each workspace document before the conversations in that workspace.
        for (index, file) in plan.files.enumerated() {
            try environment.willBegin(.file(index))
            try control.check()
            try autoreleasepool {
                try MinibrainImportFailure.explaining(file.tree.path(file.source)) {
                    switch file.content {
                    case .verbatim: try file.tree.copy(file.source, to: stage.url(file.destination))
                    case .attachment:
                        try file.tree.copy(file.source, to: stage.url(file.destination))
                        report.counts.attachments += 1
                    case let .workspace(position):
                        let result = try transform.importedWorkspace(document(plan.workspaces[position], plan), isForeignCheckout: folders.contains)
                        if !result.removedFolders.isEmpty { lostFolders.insert(position) }
                        report.omissions += result.removedFolders.map {
                            .init(item: file.destination + ": " + ($0 as NSString).lastPathComponent, reason: .managedCheckout)
                        }
                        try stage.write(result.data, to: file.destination)
                    case let .session(id, position):
                        let owner = plan.workspaces[position].id
                        let result = try transform.importedSession(
                            file.tree.read(file.source), id: id, workspaceID: owner,
                            workspaceLostFolders: lostFolders.contains(position), blockedReason: blockedReason
                        )
                        // Former links name no workspace, and a consolidated one cannot be opened through a link.
                        if sessions[id] == nil || !plan.workspaces[position].isConsolidated { sessions[id] = (owner, result.name) }
                        report.counts.conversations += 1
                        if result.isBlocked { report.counts.blockedConversations += 1 }
                        report.omissions += attachments.takeMissing().map { .init(item: file.destination + ": " + $0, reason: .attachmentUnavailable) }
                        try stage.write(result.data, to: file.destination)
                    case let .chat(id, position):
                        try stage.write(
                            transform.importedChat(file.tree.read(file.source), id: id, workspaceID: plan.workspaces[position].id), to: file.destination
                        )
                        report.counts.chats += 1
                    case .windows:
                        try stage.write(MinibrainImportRecordTransform.importedWindows(file.tree.read(file.source), workspaceIDs: workspaceIDs), to: file.destination)
                    case .settings:
                        try stage.write(MinibrainImportRecordTransform.importedSettings(file.tree.read(file.source), workspaceIDs: workspaceIDs), to: file.destination)
                    }
                }
            }
            completed += file.bytes
            progress(Progress(completedBytes: completed, totalBytes: total))
        }
        try attachments.verify(in: stage)
        return sessions
    }

    private func document(_ workspace: MinibrainImportPlan.Workspace, _ plan: MinibrainImportPlan) throws -> DomainWorkspaceDocument {
        let journal = try workspace.journal.map { path in
            try MinibrainImportFailure.explaining(plan.state.path(path)) { try DomainWorkspaceCapture.journal(plan.state.read(path)) }
        }
        guard let document = try MinibrainImportPlanBuilder.document(
            id: workspace.id, url: workspace.fileURL, tree: workspace.tree, directory: workspace.directory, journal: journal
        ) else { throw MinibrainImportFailure.incomplete }
        return document
    }

    /// Recovers a private copy of the grouped conversations, then keeps those whose owner was imported.
    private func copyOracle(
        _ plan: MinibrainImportPlan, _ stage: Stage, _ report: inout MinibrainImportReport, sessions: Set<UUID>
    ) throws {
        guard !plan.oracleFiles.isEmpty else { return }
        let prefix = MinibrainImportPlanBuilder.runtimeDirectory(plan.source.locations) + "/oracle/"
        let copy = try Stage(scratch: stage.scratch.appendingPathComponent("oracle-source", isDirectory: true))
        for path in plan.oracleFiles {
            try control.check()
            try plan.state.copy(path, to: copy.url(String(path.dropFirst(prefix.count))))
        }
        let none = stage.scratch.appendingPathComponent("oracle-none", isDirectory: true)
        try MinibrainProfileAdmission.makePrivateDirectory(none)
        let owners = sessions.union(plan.workspaces.map(\.id))
        let directory = MinibrainImportPlanBuilder.runtimeDirectory(destination) + "/oracle"
        let omitted = try OracleDebugRetention.combine(
            releaseRoot: copy.payload, debugRoot: none, destination: stage.directory(directory),
            isRetained: { owner in
                !owner.identifier.split(whereSeparator: { $0 == ":" || $0 == "/" }).contains { UUID(uuidString: String($0)).map(owners.contains) == true }
            },
            checkCancellation: control.check
        )
        report.omissions += omitted.map { .init(item: "Oracle/" + $0.path, reason: .unsupportedOrDamaged) }
        report.counts.oracleConversations = try stage.rewriteOracleGroups(in: directory) {
            try MinibrainImportRecordTransform(workspaceRoot: destination.workspaceRoot).detachedOracleGroup($0)
        }
    }

    // MARK: - Evidence

    private func requireUnchanged(_ plan: MinibrainImportPlan) throws {
        try control.check()
        try requireQuiet(plan.trees.map(\.root))
        for tree in plan.trees {
            try tree.verify()
        }
        let current = try MinibrainImportPreferences.read(plan.source.domain, environment.preferences)
        guard MakeWorkDefaultsMigration.propertyListEqual(current, plan.source.preferences) else {
            throw MinibrainImportFailure.preferencesChanged(plan.source.domain)
        }
    }

    private func requireQuiet(_ roots: [URL]) throws {
        try control.check()
        let findings = try RunningProductScan.findings(
            processes: environment.processes(), applications: environment.applications(), roots: roots.map { $0.resolvingSymlinksInPath() }
        )
        guard findings.isEmpty else { throw MinibrainImportFailure.running(findings.map(MinibrainImportFailure.Blocker.init)) }
    }

    /// Makes this thread fail instead of fetching a file from the cloud, even if one becomes a
    /// placeholder between being inspected and being opened.
    private static func withoutDownloading<T>(_ body: () throws -> T) throws -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw MinibrainSourceTree.Failure.unavailable("/", code: errno)
        }
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(previous, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)) }
        return try body()
    }

    /// Removes only the directory this import created, and the container when nothing else is in it.
    private static func remove(_ transaction: URL, createdAs created: stat) {
        var current = stat()
        guard lstat(transaction.path, &current) == 0, current.st_ino == created.st_ino, current.st_dev == created.st_dev,
              current.st_mode & S_IFMT == S_IFDIR
        else { return }
        try? FileManager.default.removeItem(at: transaction)
        rmdir(transaction.deletingLastPathComponent().path)
    }
}
