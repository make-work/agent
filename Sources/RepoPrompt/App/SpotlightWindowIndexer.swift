import AppKit
import Combine
import CoreSpotlight
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared
import UniformTypeIdentifiers

// MARK: - Identifiers & Item Types

enum SpotlightWindowItemID: Hashable, Sendable {
    static let prefix = MCPFilesystemIdentity.current.spotlightItemPrefix
    static let indexName = "OpenWindows"

    case window(sceneID: UUID, workspaceID: UUID)
    case agent(sceneID: UUID, workspaceID: UUID, tabID: UUID, sessionID: UUID)

    var rawValue: String {
        switch self {
        case let .window(sceneID, workspaceID):
            "\(Self.prefix)w.\(sceneID.uuidString).\(workspaceID.uuidString)"
        case let .agent(sceneID, workspaceID, tabID, sessionID):
            "\(Self.prefix)s.\(sceneID.uuidString).\(workspaceID.uuidString).\(tabID.uuidString).\(sessionID.uuidString)"
        }
    }

    var sceneID: UUID {
        switch self {
        case let .window(sceneID, _), let .agent(sceneID, _, _, _): sceneID
        }
    }

    var workspaceID: UUID {
        switch self {
        case let .window(_, workspaceID), let .agent(_, workspaceID, _, _): workspaceID
        }
    }

    var kindLogLabel: String {
        switch self {
        case .window: "window"
        case .agent: "agent"
        }
    }

    static func domainIdentifier(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (trimmed?.isEmpty == false ? trimmed : nil) ?? MCPFilesystemIdentity.current.releaseCounterpart.launchBundleIdentifier
        return "\(base).\(MCPFilesystemIdentity.current.spotlightDomainSuffix)"
    }

    init?(rawValue: String) {
        guard rawValue.hasPrefix(Self.prefix) else { return nil }
        let parts = rawValue.dropFirst(Self.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        switch parts.first {
        case "w":
            guard parts.count == 3,
                  let sceneID = Self.parseCanonicalUUID(parts[1]),
                  let workspaceID = Self.parseCanonicalUUID(parts[2]) else { return nil }
            self = .window(sceneID: sceneID, workspaceID: workspaceID)
        case "s":
            guard parts.count == 5,
                  let sceneID = Self.parseCanonicalUUID(parts[1]),
                  let workspaceID = Self.parseCanonicalUUID(parts[2]),
                  let tabID = Self.parseCanonicalUUID(parts[3]),
                  let sessionID = Self.parseCanonicalUUID(parts[4]) else { return nil }
            self = .agent(sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        default:
            return nil
        }
    }

    private static func parseCanonicalUUID(_ slice: Substring) -> UUID? {
        guard slice.count == 36 else { return nil }
        let string = String(slice)
        guard let uuid = UUID(uuidString: string), uuid.uuidString == string else { return nil }
        return uuid
    }
}

struct SpotlightWindowItemRecord: Equatable, Sendable {
    let id: SpotlightWindowItemID
    let title: String
    let displayName: String
    let contentDescription: String?
    let keywords: [String]?
}

struct SpotlightSearchableItemPayload: Equatable, Sendable {
    let record: SpotlightWindowItemRecord
    let domainIdentifier: String
    let expirationDate: Date
}

// MARK: - Label Validation

enum SpotlightLabelValidator {
    static let maxLength = 128

    private static let urlSchemeRegex = try? NSRegularExpression(pattern: #"(?i)\b[a-z][a-z0-9+.-]{1,31}://"#)
    private static let inlineSchemeRegex = try? NSRegularExpression(pattern: #"(?i)\b(?:mailto|data|javascript|tel|urn):"#)
    private static let wwwURLRegex = try? NSRegularExpression(pattern: #"(?i)\bwww\.[a-z0-9-]+(?:\.[a-z0-9-]+)+"#)
    private static let rejectedPathRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s(\[{"'`“”‘’<>|&=;:,])(?:/+[^\s/]|~/|\.\.?/|\\|[A-Za-z]:[\\/])"#
    )

    static func validate(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String? {
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= maxLength else { return nil }
        guard !containsRejectedPath(trimmed), !containsRejectedURL(trimmed) else { return nil }
        guard AgentSessionLinkTextRedactor.redact(trimmed, homeDirectory: homeDirectory) == trimmed else { return nil }
        return trimmed
    }

    private static func containsRejectedPath(_ value: String) -> Bool {
        if value.hasPrefix("/") { return true }
        let range = NSRange(value.startIndex..., in: value)
        return rejectedPathRegex?.firstMatch(in: value, range: range) != nil
    }

    private static func containsRejectedURL(_ value: String) -> Bool {
        if value.contains("://") { return true }
        let range = NSRange(value.startIndex..., in: value)
        return urlSchemeRegex?.firstMatch(in: value, range: range) != nil
            || inlineSchemeRegex?.firstMatch(in: value, range: range) != nil
            || wwwURLRegex?.firstMatch(in: value, range: range) != nil
    }
}

// MARK: - Scheduling & Index Adapter

protocol SpotlightScheduledWork: AnyObject, Sendable {
    func cancel()
}

protocol SpotlightWindowScheduler: Sendable {
    func now() -> Date
    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SpotlightScheduledWork
}

final class LiveSpotlightWindowScheduler: SpotlightWindowScheduler, @unchecked Sendable {
    private let queue: DispatchQueue

    init(label: String = "com.repoprompt.spotlight.scheduler") {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func now() -> Date {
        Date()
    }

    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SpotlightScheduledWork {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let state = LockedWorkState(timer: timer)
        timer.schedule(deadline: .now() + max(0, delay))
        timer.setEventHandler {
            guard state.markFired() else { return }
            timer.cancel()
            action()
        }
        timer.resume()
        return state
    }

    private final class LockedWorkState: SpotlightScheduledWork, @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var timer: DispatchSourceTimer?

        init(timer: DispatchSourceTimer) {
            self.timer = timer
        }

        func markFired() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return false }
            finished = true
            timer = nil
            return true
        }

        func cancel() {
            lock.lock()
            let pending = timer
            finished = true
            timer = nil
            lock.unlock()
            pending?.cancel()
        }
    }
}

protocol SpotlightSearchableIndexAdapter: Sendable {
    func isIndexingAvailable() -> Bool
    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws
    func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws
    func indexSearchableItems(_ items: [SpotlightSearchableItemPayload]) async throws
}

final class CoreSpotlightIndexClient: SpotlightSearchableIndexAdapter, @unchecked Sendable {
    private let searchableIndex: CSSearchableIndex

    init(searchableIndex: CSSearchableIndex) {
        self.searchableIndex = searchableIndex
    }

    func isIndexingAvailable() -> Bool {
        CSSearchableIndex.isIndexingAvailable()
    }

    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            searchableIndex.deleteSearchableItems(withDomainIdentifiers: domainIdentifiers) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            searchableIndex.deleteSearchableItems(withIdentifiers: identifiers) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    func indexSearchableItems(_ items: [SpotlightSearchableItemPayload]) async throws {
        let searchableItems = items.map(Self.makeCSSearchableItem)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            searchableIndex.indexSearchableItems(searchableItems) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static func makeCSSearchableItem(from payload: SpotlightSearchableItemPayload) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = payload.record.title
        attributes.displayName = payload.record.displayName
        if let contentDescription = payload.record.contentDescription { attributes.contentDescription = contentDescription }
        if let keywords = payload.record.keywords, !keywords.isEmpty { attributes.keywords = keywords }
        let item = CSSearchableItem(
            uniqueIdentifier: payload.record.id.rawValue,
            domainIdentifier: payload.domainIdentifier,
            attributeSet: attributes
        )
        item.expirationDate = payload.expirationDate
        return item
    }
}

final class SpotlightOnceAcknowledgement: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func acknowledgeOnce() {
        lock.lock()
        let callback = handler
        handler = nil
        lock.unlock()
        callback?()
    }
}

final class SpotlightSearchableIndexDelegateBridge: NSObject, CSSearchableIndexDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var worker: SpotlightIndexWorker?

    func attach(worker: SpotlightIndexWorker?) {
        lock.lock()
        self.worker = worker
        lock.unlock()
    }

    private func currentWorker() -> SpotlightIndexWorker? {
        lock.lock()
        defer { lock.unlock() }
        return worker
    }

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
    ) {
        let ack = SpotlightOnceAcknowledgement(acknowledgementHandler)
        guard let worker = currentWorker() else { ack.acknowledgeOnce()
            return
        }
        let adapter = CoreSpotlightIndexClient(searchableIndex: searchableIndex)
        Task { await worker.handleReindexAll(adapter: adapter, acknowledgement: ack) }
    }

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void
    ) {
        let ack = SpotlightOnceAcknowledgement(acknowledgementHandler)
        guard let worker = currentWorker() else { ack.acknowledgeOnce()
            return
        }
        let adapter = CoreSpotlightIndexClient(searchableIndex: searchableIndex)
        Task { await worker.handleReindexIdentifiers(identifiers, adapter: adapter, acknowledgement: ack) }
    }
}

// MARK: - Off-Main Worker

struct SpotlightRawWindowSnapshot: Equatable, Sendable {
    let windowID: Int
    let sceneID: UUID
    let workspaceID: UUID
    let workspaceDisplayName: String
    let workspaceBaseName: String
}

struct SpotlightRawAgentSnapshot: Equatable, Sendable {
    let windowID: Int
    let sceneID: UUID
    let workspaceID: UUID
    let tabID: UUID
    let sessionID: UUID
    let tabName: String
    let workspaceDisplayName: String
    let workspaceBaseName: String
}

struct SpotlightCaptureDelta: Sendable {
    var updatedWindows: [Int: SpotlightRawWindowSnapshot] = [:]
    var removedWindowIDs: Set<Int> = []
    var updatedAgents: [UUID: SpotlightRawAgentSnapshot] = [:]
    var removedSessionIDs: Set<UUID> = []

    var isEmpty: Bool {
        updatedWindows.isEmpty && removedWindowIDs.isEmpty && updatedAgents.isEmpty && removedSessionIDs.isEmpty
    }
}

enum SpotlightExternalTrigger: Sendable {
    case appActivated
    case systemDidWake
}

enum SpotlightIndexErrorClassifier {
    static func isPermanent(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == CSIndexError.errorDomain else { return false }
        switch nsError.code {
        case CSIndexError.Code.indexingUnsupported.rawValue,
             CSIndexError.Code.quotaExceeded.rawValue,
             CSIndexError.Code.invalidItemError.rawValue:
            return true
        default:
            return false
        }
    }

    static func isIndexingUnsupported(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CSIndexError.errorDomain
            && nsError.code == CSIndexError.Code.indexingUnsupported.rawValue
    }
}

final class SpotlightAtomicFreezeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var frozen = false

    var isFrozen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return frozen
    }

    func markFrozen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !frozen else { return false }
        frozen = true
        return true
    }
}

actor SpotlightIndexWorker {
    static let expiryInterval: TimeInterval = 24 * 60 * 60
    static let renewalInterval: TimeInterval = 12 * 60 * 60
    static let transientRetryDelay: TimeInterval = 5

    private struct JournaledEntry: Equatable {
        let record: SpotlightWindowItemRecord
        let indexedAt: Date
        let expirationDate: Date
    }

    private enum TransientRetryState: Equatable {
        case idle, retryScheduled, executingSingleRetry, exhaustedWaitingForSignal
    }

    private struct PendingReindexRequest {
        enum Kind { case all, identifiers([String]) }
        let adapter: any SpotlightSearchableIndexAdapter
        let kind: Kind
        let acknowledgement: SpotlightOnceAcknowledgement
    }

    private let domainIdentifier: String
    private let defaultAdapter: any SpotlightSearchableIndexAdapter
    private let scheduler: any SpotlightWindowScheduler
    private let homeDirectory: String
    private let logger: Logger
    private let freezeFlag: SpotlightAtomicFreezeFlag

    private var rawWindowsByID: [Int: SpotlightRawWindowSnapshot] = [:]
    private var rawAgentsBySessionID: [UUID: SpotlightRawAgentSnapshot] = [:]
    private var rawSessionIDsByWindowID: [Int: Set<UUID>] = [:]
    private var desired: [SpotlightWindowItemID: SpotlightWindowItemRecord] = [:]
    private var desiredWindowItemIDByWindowID: [Int: SpotlightWindowItemID] = [:]
    private var desiredAgentItemIDBySessionID: [UUID: SpotlightWindowItemID] = [:]
    private var journaled: [SpotlightWindowItemID: JournaledEntry] = [:]
    private var uncertainIDs: Set<SpotlightWindowItemID> = []
    private var forcedUpsertIDs: Set<SpotlightWindowItemID> = []
    private var forcedDeleteIDs: Set<SpotlightWindowItemID> = []
    private var pendingReindexRequests: [PendingReindexRequest] = []

    private var needsStartupReset = true
    private var needsFullReindex = false
    private var hasStarted = false
    private var isRunningOperation = false
    private var currentOperationTask: Task<Void, Never>?
    private var isFrozenForTermination: Bool {
        freezeFlag.isFrozen
    }

    private var terminationCleanupQueued = false
    private var hasPermanentUpsertFailure = false
    private var hasPermanentDeleteFailure = false
    private var hasPermanentFailure: Bool {
        hasPermanentUpsertFailure && hasPermanentDeleteFailure
    }

    private var transientRetryState: TransientRetryState = .idle
    private var retryTimer: (any SpotlightScheduledWork)?
    private var renewalTimer: (any SpotlightScheduledWork)?

    init(
        domainIdentifier: String,
        adapter: any SpotlightSearchableIndexAdapter,
        scheduler: any SpotlightWindowScheduler,
        homeDirectory: String = NSHomeDirectory(),
        freezeFlag: SpotlightAtomicFreezeFlag = SpotlightAtomicFreezeFlag(),
        logger: Logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt", category: "SpotlightWindows")
    ) {
        self.domainIdentifier = domainIdentifier
        defaultAdapter = adapter
        self.scheduler = scheduler
        self.homeDirectory = homeDirectory
        self.freezeFlag = freezeFlag
        self.logger = logger
    }

    func start() {
        guard !isFrozenForTermination, !hasStarted else { return }
        hasStarted = true
        pumpIfNeeded()
    }

    func applyDelta(_ delta: SpotlightCaptureDelta) {
        guard !isFrozenForTermination, !delta.isEmpty else { return }
        var affectedWindowIDs: Set<Int> = []
        for windowID in delta.removedWindowIDs where rawWindowsByID.removeValue(forKey: windowID) != nil {
            affectedWindowIDs.insert(windowID)
        }
        for (windowID, snapshot) in delta.updatedWindows where rawWindowsByID[windowID] != snapshot {
            rawWindowsByID[windowID] = snapshot
            affectedWindowIDs.insert(windowID)
        }

        var affectedSessionIDs: Set<UUID> = []
        for sessionID in delta.removedSessionIDs {
            if let old = rawAgentsBySessionID.removeValue(forKey: sessionID) {
                removeRawSession(sessionID, fromWindow: old.windowID)
                affectedSessionIDs.insert(sessionID)
            }
        }
        for (sessionID, snapshot) in delta.updatedAgents {
            let old = rawAgentsBySessionID[sessionID]
            guard old != snapshot else { continue }
            if let old, old.windowID != snapshot.windowID {
                removeRawSession(sessionID, fromWindow: old.windowID)
            }
            rawAgentsBySessionID[sessionID] = snapshot
            rawSessionIDsByWindowID[snapshot.windowID, default: []].insert(sessionID)
            affectedSessionIDs.insert(sessionID)
        }

        if updateDesired(affectedWindowIDs: affectedWindowIDs, affectedSessionIDs: affectedSessionIDs) {
            resetTransientParkingForSignal()
            pumpIfNeeded()
        }
    }

    func reconcileStaleHit(_ itemID: SpotlightWindowItemID) {
        guard !isFrozenForTermination, desired[itemID] == nil else { return }
        forcedDeleteIDs.insert(itemID)
        resetTransientParkingForSignal()
        pumpIfNeeded()
    }

    func noteExternalTrigger(_ trigger: SpotlightExternalTrigger) {
        guard !isFrozenForTermination, hasStarted else { return }
        resetTransientParkingForSignal()
        if trigger == .systemDidWake { scheduleRenewalTimerIfNeeded() }
        pumpIfNeeded()
    }

    func handleReindexAll(
        adapter: (any SpotlightSearchableIndexAdapter)? = nil,
        acknowledgement: SpotlightOnceAcknowledgement
    ) {
        guard !isFrozenForTermination else { acknowledgement.acknowledgeOnce()
            return
        }
        pendingReindexRequests.append(.init(adapter: adapter ?? defaultAdapter, kind: .all, acknowledgement: acknowledgement))
        resetTransientParkingForSignal()
        pumpIfNeeded()
    }

    func handleReindexIdentifiers(
        _ identifiers: [String],
        adapter: (any SpotlightSearchableIndexAdapter)? = nil,
        acknowledgement: SpotlightOnceAcknowledgement
    ) {
        guard !isFrozenForTermination else { acknowledgement.acknowledgeOnce()
            return
        }
        pendingReindexRequests.append(.init(adapter: adapter ?? defaultAdapter, kind: .identifiers(identifiers), acknowledgement: acknowledgement))
        resetTransientParkingForSignal()
        pumpIfNeeded()
    }

    func freezeForTerminationAndBestEffortCleanup() {
        _ = freezeFlag.markFrozen()
        retryTimer?.cancel()
        retryTimer = nil
        renewalTimer?.cancel()
        renewalTimer = nil
        releaseAllPendingReindexAcknowledgements()
        guard !terminationCleanupQueued else { return }
        terminationCleanupQueued = true
        pumpIfNeeded()
    }

    private func removeRawSession(_ sessionID: UUID, fromWindow windowID: Int) {
        rawSessionIDsByWindowID[windowID]?.remove(sessionID)
        if rawSessionIDsByWindowID[windowID]?.isEmpty == true { rawSessionIDsByWindowID.removeValue(forKey: windowID) }
    }

    private func updateDesired(affectedWindowIDs: Set<Int>, affectedSessionIDs: Set<UUID>) -> Bool {
        var changed = false
        var sessionsToRebuild = affectedSessionIDs
        for windowID in affectedWindowIDs {
            if let children = rawSessionIDsByWindowID[windowID] { sessionsToRebuild.formUnion(children) }
            let nextRecord = validatedWindowRecord(for: windowID)
            let previousID = desiredWindowItemIDByWindowID[windowID]
            if previousID.flatMap({ desired[$0] }) != nextRecord {
                changed = true
                if let previousID {
                    desired.removeValue(forKey: previousID)
                    desiredWindowItemIDByWindowID.removeValue(forKey: windowID)
                }
                if let nextRecord {
                    desired[nextRecord.id] = nextRecord
                    desiredWindowItemIDByWindowID[windowID] = nextRecord.id
                }
            }
        }
        for sessionID in sessionsToRebuild {
            let nextRecord = validatedAgentRecord(for: sessionID)
            let previousID = desiredAgentItemIDBySessionID[sessionID]
            if previousID.flatMap({ desired[$0] }) != nextRecord {
                changed = true
                if let previousID {
                    desired.removeValue(forKey: previousID)
                    desiredAgentItemIDBySessionID.removeValue(forKey: sessionID)
                }
                if let nextRecord {
                    desired[nextRecord.id] = nextRecord
                    desiredAgentItemIDBySessionID[sessionID] = nextRecord.id
                }
            }
        }
        return changed
    }

    private func validatedWindowRecord(for windowID: Int) -> SpotlightWindowItemRecord? {
        guard let raw = rawWindowsByID[windowID],
              let display = SpotlightLabelValidator.validate(raw.workspaceDisplayName, homeDirectory: homeDirectory),
              SpotlightLabelValidator.validate(raw.workspaceBaseName, homeDirectory: homeDirectory) != nil
        else { return nil }
        let id = SpotlightWindowItemID.window(sceneID: raw.sceneID, workspaceID: raw.workspaceID)
        return SpotlightWindowItemRecord(id: id, title: display, displayName: display, contentDescription: nil, keywords: nil)
    }

    private func validatedAgentRecord(for sessionID: UUID) -> SpotlightWindowItemRecord? {
        guard let raw = rawAgentsBySessionID[sessionID],
              let parent = rawWindowsByID[raw.windowID],
              parent.sceneID == raw.sceneID, parent.workspaceID == raw.workspaceID,
              SpotlightLabelValidator.validate(parent.workspaceDisplayName, homeDirectory: homeDirectory) != nil,
              SpotlightLabelValidator.validate(parent.workspaceBaseName, homeDirectory: homeDirectory) != nil,
              let title = SpotlightLabelValidator.validate(raw.tabName, homeDirectory: homeDirectory),
              let description = SpotlightLabelValidator.validate(raw.workspaceDisplayName, homeDirectory: homeDirectory),
              let keyword = SpotlightLabelValidator.validate(raw.workspaceBaseName, homeDirectory: homeDirectory)
        else { return nil }
        let id = SpotlightWindowItemID.agent(sceneID: raw.sceneID, workspaceID: raw.workspaceID, tabID: raw.tabID, sessionID: raw.sessionID)
        return SpotlightWindowItemRecord(id: id, title: title, displayName: title, contentDescription: description, keywords: [keyword])
    }

    private func pumpIfNeeded() {
        guard !isRunningOperation else { return }
        if isFrozenForTermination {
            guard terminationCleanupQueued else { return }
            isRunningOperation = true
            currentOperationTask = Task { [weak self] in await self?.runOperationLoop() }
            return
        }
        guard hasStarted || !pendingReindexRequests.isEmpty else { return }
        if hasPermanentFailure {
            recordRepairIntentAndDrainPendingReindexRequestsForParking()
            return
        }
        if transientRetryState != .idle, transientRetryState != .executingSingleRetry, pendingReindexRequests.isEmpty { return }
        isRunningOperation = true
        currentOperationTask = Task { [weak self] in await self?.runOperationLoop() }
    }

    private func runOperationLoop() async {
        defer {
            if !pendingReindexRequests.isEmpty {
                recordRepairIntentAndDrainPendingReindexRequestsForParking()
            }
            isRunningOperation = false
            currentOperationTask = nil
            if isFrozenForTermination, terminationCleanupQueued {
                pumpIfNeeded()
            }
        }
        while true {
            if isFrozenForTermination {
                releaseAllPendingReindexAcknowledgements()
                if terminationCleanupQueued {
                    terminationCleanupQueued = false
                    await performTerminationDomainCleanup()
                }
                return
            }
            if hasPermanentFailure {
                recordRepairIntentAndDrainPendingReindexRequestsForParking()
                return
            }
            if !pendingReindexRequests.isEmpty {
                let request = pendingReindexRequests.removeFirst()
                guard await processReindexRequest(request) else { return }
                continue
            }
            guard hasStarted, transientRetryState == .idle || transientRetryState == .executingSingleRetry else { return }

            if needsStartupReset {
                guard !hasPermanentDeleteFailure else { return }
                guard await performDomainReset(using: defaultAdapter) else { return }
                continue
            }
            let deleteIDs = computePendingDeleteIDs()
            if !deleteIDs.isEmpty, !hasPermanentDeleteFailure {
                guard await performDelete(ids: deleteIDs, using: defaultAdapter) else { return }
                continue
            }
            if !hasPermanentUpsertFailure {
                let now = scheduler.now()
                let wasFullReindex = needsFullReindex
                let upsertRecords = computePendingUpsertRecords(now: now)
                if !upsertRecords.isEmpty {
                    let succeeded = await performUpsert(records: upsertRecords, now: now, using: defaultAdapter)
                    if !succeeded {
                        if hasPermanentUpsertFailure, !hasPermanentDeleteFailure { continue }
                        return
                    }
                    if wasFullReindex { needsFullReindex = false }
                    continue
                }
                if wasFullReindex, desired.isEmpty { needsFullReindex = false }
            }
            if transientRetryState == .executingSingleRetry { transientRetryState = .idle }
            scheduleRenewalTimerIfNeeded()
            return
        }
    }

    private func computePendingDeleteIDs() -> [SpotlightWindowItemID] {
        var ids: Set<SpotlightWindowItemID> = []
        for id in journaled.keys where desired[id] == nil {
            ids.insert(id)
        }
        for id in uncertainIDs where desired[id] == nil {
            ids.insert(id)
        }
        for id in forcedDeleteIDs where desired[id] == nil {
            ids.insert(id)
        }
        return ids.sorted { $0.rawValue < $1.rawValue }
    }

    private func computePendingUpsertRecords(now: Date) -> [SpotlightWindowItemRecord] {
        desired.values.filter { record in
            if needsFullReindex { return true }
            guard let entry = journaled[record.id] else { return true }
            return entry.record != record || uncertainIDs.contains(record.id) || forcedUpsertIDs.contains(record.id)
                || now.timeIntervalSince(entry.indexedAt) >= Self.renewalInterval
        }.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    private func recordReindexRepairIntent(for kind: PendingReindexRequest.Kind) {
        switch kind {
        case .all:
            needsFullReindex = true
            forcedDeleteIDs.formUnion(computePendingDeleteIDs())
            forcedUpsertIDs.formUnion(desired.keys)
        case let .identifiers(rawIDs):
            for raw in rawIDs {
                guard let id = SpotlightWindowItemID(rawValue: raw) else { continue }
                uncertainIDs.insert(id)
                if desired[id] == nil {
                    forcedDeleteIDs.insert(id)
                } else {
                    forcedUpsertIDs.insert(id)
                }
            }
        }
    }

    private func processReindexRequest(_ request: PendingReindexRequest) async -> Bool {
        defer { request.acknowledgement.acknowledgeOnce() }
        recordReindexRepairIntent(for: request.kind)
        let adapter = request.adapter
        guard checkAvailability(using: adapter) else {
            handleTransientFailure()
            return false
        }
        switch request.kind {
        case .all:
            let desiredCount = desired.count
            logger.info("operation=reindexAll count=\(desiredCount, privacy: .public)")
            if needsStartupReset || desired.isEmpty {
                if !hasPermanentDeleteFailure {
                    guard await performDomainReset(using: adapter) else { return false }
                }
            } else {
                let pendingDeletes = computePendingDeleteIDs()
                if !pendingDeletes.isEmpty, !hasPermanentDeleteFailure {
                    guard await performDelete(ids: pendingDeletes, using: adapter) else { return false }
                }
            }
            guard !isFrozenForTermination, !needsStartupReset else { return false }
            let postAwaitDeletes = computePendingDeleteIDs()
            if !postAwaitDeletes.isEmpty, !hasPermanentDeleteFailure {
                guard await performDelete(ids: postAwaitDeletes, using: adapter) else { return false }
                guard !isFrozenForTermination else { return false }
            }
            let records = desired.values.sorted { $0.id.rawValue < $1.id.rawValue }
            if !records.isEmpty {
                guard !hasPermanentUpsertFailure else { return true }
                let succeeded = await performUpsert(records: records, now: scheduler.now(), using: adapter)
                if succeeded { needsFullReindex = false }
                return succeeded || (hasPermanentUpsertFailure && !hasPermanentDeleteFailure)
            }
            needsFullReindex = false
            return true
        case let .identifiers(rawIDs):
            var ownedIDs: [SpotlightWindowItemID] = []
            var seen: Set<SpotlightWindowItemID> = []
            var ignoredCount = 0
            for raw in rawIDs {
                if let parsed = SpotlightWindowItemID(rawValue: raw) {
                    if seen.insert(parsed).inserted { ownedIDs.append(parsed) }
                } else {
                    ignoredCount += 1
                }
            }
            logger.info("operation=reindexIdentifiers owned=\(ownedIDs.count, privacy: .public) ignored=\(ignoredCount, privacy: .public)")
            if needsStartupReset {
                guard !hasPermanentDeleteFailure else { return false }
                guard await performDomainReset(using: adapter) else { return false }
                guard !isFrozenForTermination else { return false }
            } else {
                let toDelete = ownedIDs.filter { desired[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
                if !toDelete.isEmpty, !hasPermanentDeleteFailure {
                    guard await performDelete(ids: toDelete, using: adapter) else { return false }
                }
                guard !isFrozenForTermination else { return false }
                let deletedSet = Set(toDelete)
                let newlyVanished = ownedIDs.filter { !deletedSet.contains($0) && desired[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
                if !newlyVanished.isEmpty, !hasPermanentDeleteFailure {
                    guard await performDelete(ids: newlyVanished, using: adapter) else { return false }
                    guard !isFrozenForTermination else { return false }
                }
            }
            guard !needsStartupReset else { return false }
            let currentToUpsert = ownedIDs.compactMap { desired[$0] }.sorted { $0.id.rawValue < $1.id.rawValue }
            if !currentToUpsert.isEmpty, !hasPermanentUpsertFailure {
                let succeeded = await performUpsert(records: currentToUpsert, now: scheduler.now(), using: adapter)
                return succeeded || (hasPermanentUpsertFailure && !hasPermanentDeleteFailure)
            }
            return true
        }
    }

    private func performDomainReset(using adapter: any SpotlightSearchableIndexAdapter) async -> Bool {
        guard checkAvailability(using: adapter) else { handleTransientFailure()
            return false
        }
        do {
            try await adapter.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier])
            needsStartupReset = false
            journaled.removeAll()
            uncertainIDs.removeAll()
            forcedDeleteIDs.removeAll()
            forcedUpsertIDs.removeAll()
            if desired.isEmpty { needsFullReindex = false }
            clearRetryStateAfterSuccess()
            logger.info("operation=reset status=succeeded")
            return true
        } catch {
            logOperationFailure(operation: "reset", count: 1, error: error)
            handleOperationError(error, isUpsert: false)
            return false
        }
    }

    private func performDelete(ids: [SpotlightWindowItemID], using adapter: any SpotlightSearchableIndexAdapter) async -> Bool {
        guard checkAvailability(using: adapter) else {
            uncertainIDs.formUnion(ids)
            handleTransientFailure()
            return false
        }
        do {
            try await adapter.deleteSearchableItems(withIdentifiers: ids.map(\.rawValue))
            for id in ids {
                journaled.removeValue(forKey: id)
                uncertainIDs.remove(id)
                forcedDeleteIDs.remove(id)
                forcedUpsertIDs.remove(id)
            }
            clearRetryStateAfterSuccess()
            logger.info("operation=delete count=\(ids.count, privacy: .public) status=succeeded")
            return true
        } catch {
            uncertainIDs.formUnion(ids)
            logOperationFailure(operation: "delete", count: ids.count, error: error)
            handleOperationError(error, isUpsert: false)
            return false
        }
    }

    private func performUpsert(
        records: [SpotlightWindowItemRecord],
        now: Date,
        using adapter: any SpotlightSearchableIndexAdapter
    ) async -> Bool {
        guard !isFrozenForTermination else { return false }
        guard checkAvailability(using: adapter) else {
            uncertainIDs.formUnion(records.map(\.id))
            handleTransientFailure()
            return false
        }
        let expirationDate = now.addingTimeInterval(Self.expiryInterval)
        let payloads = records.map {
            SpotlightSearchableItemPayload(record: $0, domainIdentifier: domainIdentifier, expirationDate: expirationDate)
        }
        do {
            try await adapter.indexSearchableItems(payloads)
            for record in records {
                journaled[record.id] = JournaledEntry(record: record, indexedAt: now, expirationDate: expirationDate)
                uncertainIDs.remove(record.id)
                forcedUpsertIDs.remove(record.id)
            }
            clearRetryStateAfterSuccess()
            logger.info("operation=upsert count=\(records.count, privacy: .public) status=succeeded")
            return true
        } catch {
            uncertainIDs.formUnion(records.map(\.id))
            logOperationFailure(operation: "upsert", count: records.count, error: error)
            handleOperationError(error, isUpsert: true)
            return false
        }
    }

    private func performTerminationDomainCleanup() async {
        guard defaultAdapter.isIndexingAvailable() else { return }
        do {
            try await defaultAdapter.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier])
            logger.info("operation=terminationReset status=succeeded")
        } catch {
            logOperationFailure(operation: "terminationReset", count: 1, error: error)
        }
    }

    private func checkAvailability(using adapter: any SpotlightSearchableIndexAdapter) -> Bool {
        let available = adapter.isIndexingAvailable()
        if !available { logger.info("operation=availability available=false") }
        return available
    }

    private func handleOperationError(_ error: Error, isUpsert: Bool) {
        if SpotlightIndexErrorClassifier.isPermanent(error) {
            if isUpsert {
                hasPermanentUpsertFailure = true
                renewalTimer?.cancel()
                renewalTimer = nil
                if hasPermanentDeleteFailure {
                    retryTimer?.cancel()
                    retryTimer = nil
                    transientRetryState = .idle
                    recordRepairIntentAndDrainPendingReindexRequestsForParking()
                }
            } else {
                hasPermanentDeleteFailure = true
                if SpotlightIndexErrorClassifier.isIndexingUnsupported(error) {
                    hasPermanentUpsertFailure = true
                    renewalTimer?.cancel()
                    renewalTimer = nil
                }
                if hasPermanentUpsertFailure {
                    retryTimer?.cancel()
                    retryTimer = nil
                    transientRetryState = .idle
                    recordRepairIntentAndDrainPendingReindexRequestsForParking()
                }
            }
            return
        }
        handleTransientFailure()
    }

    private func handleTransientFailure() {
        guard !isFrozenForTermination, !hasPermanentFailure else { return }
        switch transientRetryState {
        case .idle:
            transientRetryState = .retryScheduled
            retryTimer?.cancel()
            retryTimer = scheduler.schedule(after: Self.transientRetryDelay) { [weak self] in
                Task { [weak self] in await self?.handleScheduledTransientRetry() }
            }
        case .executingSingleRetry:
            transientRetryState = .exhaustedWaitingForSignal
        case .retryScheduled, .exhaustedWaitingForSignal:
            break
        }
    }

    private func handleScheduledTransientRetry() {
        guard !isFrozenForTermination, !hasPermanentFailure, transientRetryState == .retryScheduled else { return }
        retryTimer = nil
        transientRetryState = .executingSingleRetry
        guard !isRunningOperation else { return }
        isRunningOperation = true
        currentOperationTask = Task { [weak self] in await self?.runOperationLoop() }
    }

    private func clearRetryStateAfterSuccess() {
        transientRetryState = .idle
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func resetTransientParkingForSignal() {
        guard !hasPermanentFailure else { return }
        if transientRetryState == .exhaustedWaitingForSignal || transientRetryState == .retryScheduled {
            retryTimer?.cancel()
            retryTimer = nil
            transientRetryState = .idle
        }
    }

    private func scheduleRenewalTimerIfNeeded() {
        renewalTimer?.cancel()
        renewalTimer = nil
        guard !isFrozenForTermination, !hasPermanentUpsertFailure,
              let earliestIndexedAt = journaled.values.map(\.indexedAt).min() else { return }
        let delay = max(0, earliestIndexedAt.addingTimeInterval(Self.renewalInterval).timeIntervalSince(scheduler.now()))
        renewalTimer = scheduler.schedule(after: delay) { [weak self] in
            Task { [weak self] in await self?.handleRenewalTimerFired() }
        }
    }

    private func handleRenewalTimerFired() {
        guard !isFrozenForTermination, !hasPermanentUpsertFailure else { return }
        renewalTimer = nil
        pumpIfNeeded()
    }

    private func recordRepairIntentAndDrainPendingReindexRequestsForParking() {
        guard !pendingReindexRequests.isEmpty else { return }
        let requests = pendingReindexRequests
        pendingReindexRequests.removeAll()
        for request in requests {
            if !isFrozenForTermination {
                recordReindexRepairIntent(for: request.kind)
            }
            request.acknowledgement.acknowledgeOnce()
        }
    }

    private func releaseAllPendingReindexAcknowledgements() {
        guard !pendingReindexRequests.isEmpty else { return }
        let requests = pendingReindexRequests
        pendingReindexRequests.removeAll()
        for request in requests {
            request.acknowledgement.acknowledgeOnce()
        }
    }

    private func logOperationFailure(operation: String, count: Int, error: Error) {
        let nsError = error as NSError
        logger.error("operation=\(operation, privacy: .public) count=\(count, privacy: .public) status=failed domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)")
    }

    #if DEBUG
        func test_snapshotState() -> (
            desired: [SpotlightWindowItemID: SpotlightWindowItemRecord],
            journaled: [SpotlightWindowItemID: SpotlightWindowItemRecord],
            uncertain: Set<SpotlightWindowItemID>,
            needsStartupReset: Bool,
            hasPermanentFailure: Bool,
            hasPermanentUpsertFailure: Bool,
            isRunningOperation: Bool,
            isFrozen: Bool
        ) {
            (
                desired,
                journaled.mapValues(\.record),
                uncertainIDs,
                needsStartupReset,
                hasPermanentFailure,
                hasPermanentUpsertFailure,
                isRunningOperation,
                isFrozenForTermination
            )
        }
    #endif

    func waitUntilIdle() async {
        while let task = currentOperationTask {
            await task.value
        }
    }
}

/// Thin `@MainActor` adapter reading dirty window/session summaries; ready for `AgentSessionDirectory`.
@MainActor
private final class LiveSpotlightCaptureSource: SpotlightCaptureSource {
    private weak var owner: SpotlightWindowIndexer?

    func attach(owner: SpotlightWindowIndexer) {
        self.owner = owner
    }

    func captureWindowAndTabFacts(request: SpotlightWindowTabCaptureRequest) async -> SpotlightWindowTabCaptureResult {
        owner?.captureLiveWindowAndTabFacts(request: request)
            ?? SpotlightWindowTabCaptureResult(
                refreshedWindowSnapshots: [:],
                fullScansByWindowID: [:],
                specificScansByWindowID: [:]
            )
    }

    func captureSessionFacts(requests: [SpotlightSessionCaptureRequest]) async -> [UUID: SpotlightSessionCaptureFacts] {
        await owner?.captureLiveSessionFacts(requests: requests) ?? [:]
    }

    func syncTrackedSessionObservations(added: Set<UUID>, removed: Set<UUID>) async {
        await owner?.syncLiveDeletionObservations(added: added, removed: removed)
    }
}

// MARK: - Main-Actor Observer Shell

@MainActor
protocol WindowStatesSpotlightObserving: AnyObject {
    func windowStatesManagerDidRegisterWindow(_ state: WindowState, host: MainWindowSceneHost)
    func windowStatesManagerDidUnregisterWindow(_ state: WindowState)
    func windowStatesManagerDidSettleRestore(_ outcome: WindowRestoreCoordinator.Outcome)
    func windowStatesManagerDidRekeyScene(for state: WindowState, previousSceneID: UUID)
    func windowStatesManagerDidBeginClosingWindow(_ state: WindowState)
    func windowStatesManagerDidChangeWindowAttachment(_ state: WindowState)
    func windowStatesManagerDidChangeCoherentWorkspaceTitle(_ state: WindowState)
}

@MainActor
final class SpotlightWindowIndexer: WindowStatesSpotlightObserving {
    static let flushDelay: TimeInterval = 0.2

    private struct CatalogWindowState: Equatable {
        let activeWorkspaceID: UUID?
        let isAvailable: Bool
        let acceptsMutations: Bool
        let storagePath: String?
        let composeTabsDecodeWasLossy: Bool
    }

    @MainActor
    private final class WindowRegistration {
        let windowID: Int
        weak var window: WindowState?
        weak var host: MainWindowSceneHost?
        var lastSceneID: UUID
        var lastActiveWorkspaceID: UUID?
        var lastCatalogState: CatalogWindowState?
        var cancellables: Set<AnyCancellable> = []

        init(window: WindowState, host: MainWindowSceneHost) {
            windowID = window.windowID
            self.window = window
            self.host = host
            lastSceneID = window.sceneID
        }
    }

    private weak var windowStatesManager: WindowStatesManager?
    private let deletionRegistry: AgentSessionDeletionRegistry
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let freezeFlag = SpotlightAtomicFreezeFlag()
    private let worker: SpotlightIndexWorker
    private let workerDispatch = SpotlightWorkerDispatchSerial()
    private let pendingQueue: SpotlightPendingDirtyQueue
    private let captureCoordinator: SpotlightCaptureCoordinator
    private let retainedSearchableIndex: CSSearchableIndex?
    private let indexDelegateBridge: SpotlightSearchableIndexDelegateBridge?
    #if DEBUG
        private let debugCounters = SpotlightCaptureDebugCounters()
    #endif

    private var hasStarted = false
    private var hasSettledLaunchRestore = false
    private var isFrozen = false
    private var registrationsByWindowID: [Int: WindowRegistration] = [:]
    private var windowIDsByActiveWorkspaceID: [UUID: Set<Int>] = [:]
    private var deletionObservationTokensBySessionID: [UUID: UUID] = [:]
    private var globalCancellables: Set<AnyCancellable> = []

    #if DEBUG
        nonisolated var test_windowsVisitedCount: Int {
            debugCounters.windowsVisitedCount
        }

        nonisolated var test_tabRowsVisitedCount: Int {
            debugCounters.tabRowsVisitedCount
        }

        nonisolated var test_sessionsEvaluatedCount: Int {
            debugCounters.sessionsEvaluatedCount
        }

        nonisolated var test_bindingLookupsCount: Int {
            debugCounters.bindingLookupsCount
        }

        nonisolated var test_metadataMembershipEventsCount: Int {
            debugCounters.metadataMembershipEventsCount
        }

        nonisolated var test_flushCount: Int {
            debugCounters.flushCount
        }

        nonisolated func test_resetCounters() {
            debugCounters.reset()
        }

        nonisolated func test_workerSnapshot() async -> (
            desired: [SpotlightWindowItemID: SpotlightWindowItemRecord],
            journaled: [SpotlightWindowItemID: SpotlightWindowItemRecord],
            uncertain: Set<SpotlightWindowItemID>,
            needsStartupReset: Bool,
            hasPermanentFailure: Bool,
            hasPermanentUpsertFailure: Bool,
            isRunningOperation: Bool,
            isFrozen: Bool
        ) {
            await worker.test_snapshotState()
        }

        nonisolated func test_handleReindexAll(
            adapter: (any SpotlightSearchableIndexAdapter)? = nil,
            acknowledgementHandler: @escaping @Sendable () -> Void
        ) async {
            await worker.handleReindexAll(
                adapter: adapter,
                acknowledgement: SpotlightOnceAcknowledgement(acknowledgementHandler)
            )
        }

        nonisolated func test_handleReindexIdentifiers(
            _ identifiers: [String],
            adapter: (any SpotlightSearchableIndexAdapter)? = nil,
            acknowledgementHandler: @escaping @Sendable () -> Void
        ) async {
            await worker.handleReindexIdentifiers(
                identifiers,
                adapter: adapter,
                acknowledgement: SpotlightOnceAcknowledgement(acknowledgementHandler)
            )
        }

        nonisolated var test_hasPendingDebounceTimer: Bool {
            pendingQueue.hasPendingTimer
        }

        nonisolated func test_flushWorkerDispatches() async {
            await pendingQueue.waitUntilFlushesIdle()
            await workerDispatch.waitUntilDrained()
        }

        nonisolated func test_drainWorker() async {
            await pendingQueue.waitUntilFlushesIdle()
            await workerDispatch.waitUntilDrained()
            await worker.waitUntilIdle()
        }
    #endif

    convenience init(windowStatesManager: WindowStatesManager) {
        let bridge = SpotlightSearchableIndexDelegateBridge()
        let index = CSSearchableIndex(name: SpotlightWindowItemID.indexName)
        index.indexDelegate = bridge
        self.init(
            windowStatesManager: windowStatesManager,
            adapter: CoreSpotlightIndexClient(searchableIndex: index),
            scheduler: LiveSpotlightWindowScheduler(),
            deletionRegistry: .shared,
            notificationCenter: .default,
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter,
            domainIdentifier: SpotlightWindowItemID.domainIdentifier(),
            retainedSearchableIndex: index,
            indexDelegateBridge: bridge
        )
    }

    init(
        windowStatesManager: WindowStatesManager,
        adapter: any SpotlightSearchableIndexAdapter,
        scheduler: any SpotlightWindowScheduler,
        deletionRegistry: AgentSessionDeletionRegistry? = nil,
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        domainIdentifier: String = SpotlightWindowItemID.domainIdentifier(),
        homeDirectory: String = NSHomeDirectory(),
        retainedSearchableIndex: CSSearchableIndex? = nil,
        indexDelegateBridge: SpotlightSearchableIndexDelegateBridge? = nil,
        captureSource: (any SpotlightCaptureSource)? = nil
    ) {
        self.windowStatesManager = windowStatesManager
        self.deletionRegistry = deletionRegistry ?? .shared
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.retainedSearchableIndex = retainedSearchableIndex
        self.indexDelegateBridge = indexDelegateBridge
        let worker = SpotlightIndexWorker(
            domainIdentifier: domainIdentifier,
            adapter: adapter,
            scheduler: scheduler,
            homeDirectory: homeDirectory,
            freezeFlag: freezeFlag
        )
        self.worker = worker
        let pendingQueue = SpotlightPendingDirtyQueue(scheduler: scheduler, freezeFlag: freezeFlag)
        self.pendingQueue = pendingQueue
        indexDelegateBridge?.attach(worker: worker)
        let liveSource = captureSource == nil ? LiveSpotlightCaptureSource() : nil
        let resolvedSource: any SpotlightCaptureSource = captureSource ?? liveSource!
        #if DEBUG
            let coordinator = SpotlightCaptureCoordinator(
                pendingQueue: pendingQueue,
                captureSource: resolvedSource,
                worker: worker,
                freezeFlag: freezeFlag,
                counters: debugCounters
            )
        #else
            let coordinator = SpotlightCaptureCoordinator(
                pendingQueue: pendingQueue,
                captureSource: resolvedSource,
                worker: worker,
                freezeFlag: freezeFlag
            )
        #endif
        captureCoordinator = coordinator
        liveSource?.attach(owner: self)
        pendingQueue.setFlushHandler { [weak coordinator] in
            await coordinator?.flush()
        }
    }

    private func enqueueWorkerWork(_ work: @escaping @Sendable (SpotlightIndexWorker) async -> Void) {
        let worker = worker
        workerDispatch.enqueue { await work(worker) }
    }

    /// Only the packaged app indexes; a test or a scripted launch never does.
    static func isAvailable(
        bundleURL: URL = Bundle.main.bundleURL,
        isUnitTest: Bool = AppLaunchConfiguration.isUnitTestProcess,
        launch: AppLaunchConfiguration = .current
    ) -> Bool {
        bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame
            && !isUnitTest
            && !launch.suppressesNonessentialLaunchSideEffects
    }

    /// `removal` comes from the indexer this one replaces.
    func start(after removal: Task<Void, Never>? = nil) {
        guard !isFrozen, !hasStarted, let manager = windowStatesManager else { return }
        hasStarted = true
        manager.spotlightObserver = self
        installGlobalObservers(manager: manager)
        enqueueWorkerWork {
            await removal?.value
            await $0.start()
        }
        if case let .settled(outcome) = manager.restoreCoordinator.phase {
            handleRestoreSettled(outcome)
        }
    }

    /// Signals a dirty window directly from off-main without hopping through `@MainActor`.
    nonisolated func noteOffMainWindowDirty(_ windowID: Int, sceneID: UUID? = nil, fullSessionScan: Bool = true) {
        pendingQueue.markWindowDirty(windowID, sceneID: sceneID, fullSessionScan: fullSessionScan)
    }

    /// Signals a removed window directly from off-main without hopping through `@MainActor`.
    nonisolated func noteOffMainWindowRemoved(_ windowID: Int) {
        pendingQueue.markWindowRemoved(windowID)
    }

    /// Signals a dirty session summary directly from off-main without hopping through `@MainActor`.
    nonisolated func noteOffMainSessionDirty(_ sessionID: UUID) {
        pendingQueue.markSessionsDirty([sessionID])
    }

    func reconcileStaleHit(_ itemID: SpotlightWindowItemID) {
        guard !isFrozen else { return }
        if case let .agent(_, _, _, sessionID) = itemID,
           pendingQueue.readMirror({ $0.windowIDsBySessionID[sessionID]?.isEmpty == false })
        {
            pendingQueue.markSessionsDirty([sessionID])
        }
        var matchingWindowIDs = Set(
            registrationsByWindowID.values.compactMap { $0.lastSceneID == itemID.sceneID ? $0.windowID : nil }
        )
        matchingWindowIDs.formUnion(
            pendingQueue.readMirror { $0.sceneByWindow.compactMap { $0.value == itemID.sceneID ? $0.key : nil } }
        )
        for windowID in matchingWindowIDs {
            pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
        }
        enqueueWorkerWork { await $0.reconcileStaleHit(itemID) }
    }

    /// Ends this indexer for good and removes its entries. A replacement waits for the returned task,
    /// so a late removal cannot wipe the new entries.
    func stop() -> Task<Void, Never> {
        freezeForTermination()
        return Task { [pendingQueue, workerDispatch, worker] in
            await pendingQueue.waitUntilFlushesIdle()
            await workerDispatch.waitUntilDrained()
            await worker.waitUntilIdle()
        }
    }

    /// Synchronously stops observation, timers, and new upserts without delaying quit.
    func freezeForTermination() {
        guard !isFrozen else { return }
        isFrozen = true
        _ = freezeFlag.markFrozen()
        pendingQueue.freezeAndCancelTimerSynchronously()
        if windowStatesManager?.spotlightObserver === self { windowStatesManager?.spotlightObserver = nil }
        globalCancellables.removeAll()
        let tokens = Array(deletionObservationTokensBySessionID.values)
        deletionObservationTokensBySessionID.removeAll()
        if !tokens.isEmpty {
            Task { await AgentSessionRuntimeStore.w25CancelSubscriptions(tokens) }
        }
        for registration in registrationsByWindowID.values {
            registration.cancellables.removeAll()
            registration.window?.workspaceManager.onSpotlightCarrierChange = nil
            registration.window?.agentModeViewModel.sessionIndexStore.onSessionIndexMembershipChange = nil
        }
        registrationsByWindowID.removeAll()
        windowIDsByActiveWorkspaceID.removeAll()
        indexDelegateBridge?.attach(worker: nil)
        retainedSearchableIndex?.indexDelegate = nil
        let coordinator = captureCoordinator
        enqueueWorkerWork {
            await coordinator.reset()
            await $0.freezeForTerminationAndBestEffortCleanup()
        }
    }

    // MARK: - WindowStatesSpotlightObserving

    func windowStatesManagerDidSettleRestore(_ outcome: WindowRestoreCoordinator.Outcome) {
        guard !isFrozen, hasStarted else { return }
        handleRestoreSettled(outcome)
    }

    func windowStatesManagerDidRegisterWindow(_ state: WindowState, host: MainWindowSceneHost) {
        guard !isFrozen, hasStarted, hasSettledLaunchRestore else { return }
        registerWindowIfNeeded(state, host: host)
    }

    func windowStatesManagerDidUnregisterWindow(_ state: WindowState) {
        guard !isFrozen else { return }
        unregisterWindow(windowID: state.windowID)
    }

    func windowStatesManagerDidBeginClosingWindow(_ state: WindowState) {
        guard !isFrozen else { return }
        unregisterWindow(windowID: state.windowID)
    }

    func windowStatesManagerDidRekeyScene(for state: WindowState, previousSceneID: UUID) {
        guard !isFrozen, hasSettledLaunchRestore,
              let registration = registrationsByWindowID[state.windowID],
              registration.lastSceneID != state.sceneID else { return }
        registration.lastSceneID = state.sceneID
        pendingQueue.markWindowDirty(state.windowID, sceneID: state.sceneID, fullSessionScan: true)
    }

    func windowStatesManagerDidChangeWindowAttachment(_ state: WindowState) {
        guard !isFrozen, hasSettledLaunchRestore, registrationsByWindowID[state.windowID] != nil else { return }
        pendingQueue.markWindowDirty(state.windowID, fullSessionScan: true)
    }

    func windowStatesManagerDidChangeCoherentWorkspaceTitle(_ state: WindowState) {
        guard !isFrozen, hasSettledLaunchRestore, registrationsByWindowID[state.windowID] != nil else { return }
        pendingQueue.markWindowDirty(state.windowID, fullSessionScan: true)
    }

    private func installGlobalObservers(manager: WindowStatesManager) {
        let store = manager.agentRuntimeStore
        let runStateTask = Task { [weak self, store] in
            let stream = await store.w25ObserveWriterRunStateChanges()
            for await changedSessionIDs in stream {
                guard let self, !isFrozen else { break }
                await handleWriterRunStateChanges(changedSessionIDs, store: store)
            }
        }
        AnyCancellable { runStateTask.cancel() }.store(in: &globalCancellables)
        notificationCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, !isFrozen else { return }
                enqueueWorkerWork { await $0.noteExternalTrigger(.appActivated) }
            }
            .store(in: &globalCancellables)
        workspaceNotificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                guard let self, !isFrozen else { return }
                enqueueWorkerWork { await $0.noteExternalTrigger(.systemDidWake) }
            }
            .store(in: &globalCancellables)
    }

    private func handleRestoreSettled(_ outcome: WindowRestoreCoordinator.Outcome) {
        _ = outcome
        guard !isFrozen, !hasSettledLaunchRestore, let manager = windowStatesManager else { return }
        hasSettledLaunchRestore = true
        for host in manager.sceneHosts where !host.isClosing {
            if let state = host.readyState, !state.isClosing {
                registerWindowIfNeeded(state, host: host)
            }
        }
    }

    private func registerWindowIfNeeded(_ state: WindowState, host: MainWindowSceneHost) {
        guard !isFrozen, !state.isClosing, !host.isClosing else { return }
        let windowID = state.windowID
        if let existing = registrationsByWindowID[windowID] {
            if existing.window === state {
                pendingQueue.markWindowDirty(windowID, sceneID: state.sceneID, fullSessionScan: true)
                return
            }
            unregisterWindow(windowID: windowID)
        }
        let registration = WindowRegistration(window: state, host: host)
        registration.lastCatalogState = captureCatalogState(for: state)
        registrationsByWindowID[windowID] = registration
        pendingQueue.registerSceneID(state.sceneID, for: windowID)
        updateActiveWorkspaceMembership(windowID: windowID, newWorkspaceID: state.workspaceManager.activeWorkspaceID)

        state.workspaceManager.onceInitialized { [weak self] in
            self?.pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
        }
        state.workspaceManager.$activeWorkspaceID.dropFirst()
            .sink { [weak self] newWorkspaceID in
                guard let self, !isFrozen else { return }
                updateActiveWorkspaceMembership(windowID: windowID, newWorkspaceID: newWorkspaceID)
                if let reg = registrationsByWindowID[windowID], let window = reg.window {
                    reg.lastCatalogState = captureCatalogState(for: window)
                }
                pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
            }
            .store(in: &registration.cancellables)
        state.workspaceManager.$activeWorkspaceSwitch.dropFirst().filter { $0 == nil }
            .sink { [weak self] _ in
                self?.pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
            }
            .store(in: &registration.cancellables)
        state.agentModeViewModel.sessionIndexStore.onSessionIndexMembershipChange = { [weak self] change in
            self?.handleMetadataMembershipChange(windowID: windowID, change: change)
        }
        state.workspaceManager.onSpotlightCarrierChange = { [weak self] change in
            self?.handleWorkspaceCarrierChange(windowID: windowID, change: change)
        }
        pendingQueue.markWindowDirty(windowID, sceneID: state.sceneID, fullSessionScan: true)
    }

    private func unregisterWindow(windowID: Int) {
        guard let registration = registrationsByWindowID.removeValue(forKey: windowID) else { return }
        updateActiveWorkspaceMembership(windowID: windowID, newWorkspaceID: nil, previous: registration.lastActiveWorkspaceID)
        registration.cancellables.removeAll()
        registration.window?.workspaceManager.onSpotlightCarrierChange = nil
        registration.window?.agentModeViewModel.sessionIndexStore.onSessionIndexMembershipChange = nil
        pendingQueue.markWindowRemoved(windowID)
    }

    private func handleWorkspaceCarrierChange(windowID: Int, change: WorkspaceManagerViewModel.SpotlightCarrierChange) {
        guard !isFrozen, hasSettledLaunchRestore,
              let registration = registrationsByWindowID[windowID],
              let window = registration.window else { return }
        switch change {
        case let .tabPresentation(workspaceID, tabIDs):
            guard window.workspaceManager.activeWorkspaceID == workspaceID else { return }
            pendingQueue.markTabsDirty(windowID: windowID, tabIDs: tabIDs)
        case let .carriers(workspaceID, sessionIDs, tabIDs):
            if window.workspaceManager.activeWorkspaceID == workspaceID {
                pendingQueue.markTabsDirty(windowID: windowID, tabIDs: tabIDs)
                pendingQueue.markSessionsDirty(sessionIDs)
                let newCatalogState = captureCatalogState(for: window)
                if newCatalogState != registration.lastCatalogState {
                    registration.lastCatalogState = newCatalogState
                    pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
                }
            } else {
                let tracked = pendingQueue.readMirror { mirror in
                    Set(sessionIDs.filter { mirror.windowIDsBySessionID[$0]?.isEmpty == false })
                }
                pendingQueue.markSessionsDirty(tracked)
            }
        case .fullRebuild:
            let newCatalogState = captureCatalogState(for: window)
            let changed = newCatalogState != registration.lastCatalogState
            registration.lastCatalogState = newCatalogState
            if changed {
                pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
            } else {
                pendingQueue.markWindowFullSessionScan(windowID)
            }
        case .catalogAccepted:
            let newCatalogState = captureCatalogState(for: window)
            guard newCatalogState != registration.lastCatalogState else { return }
            registration.lastCatalogState = newCatalogState
            pendingQueue.markWindowDirty(windowID, fullSessionScan: true)
        }
    }

    private func handleWriterRunStateChanges(
        _ changedSessionIDs: Set<UUID>,
        store: AgentSessionRuntimeStore
    ) async {
        guard !isFrozen, hasSettledLaunchRestore else { return }
        let tracked = pendingQueue.readMirror { mirror in
            changedSessionIDs.filter { mirror.windowIDsBySessionID[$0]?.isEmpty == false }
        }
        guard !tracked.isEmpty else { return }
        let states = await store.w25SpotlightWriterStates(for: tracked)
        guard !isFrozen, hasSettledLaunchRestore else { return }
        var dirty: Set<UUID> = []
        for sessionID in tracked where pendingQueue.noteObservedWriter(states[sessionID] ?? .absent, for: sessionID) {
            dirty.insert(sessionID)
        }
        pendingQueue.markSessionsDirty(dirty)
    }

    private func handleMetadataMembershipChange(
        windowID: Int,
        change: AgentWorkspaceSessionIndexStore.SessionIndexMembershipChange
    ) {
        guard !isFrozen, hasSettledLaunchRestore, let window = registrationsByWindowID[windowID]?.window else { return }
        #if DEBUG
            debugCounters.addMetadataMembershipEvents()
        #endif
        switch change {
        case let .added(sessionID):
            if pendingQueue.readMirror({ $0.pendingMetaByWindow[windowID]?.contains(sessionID) == true }) {
                pendingQueue.markSessionsDirty([sessionID])
            }
        case let .removed(sessionIDs):
            let affected = pendingQueue.readMirror { mirror in
                Set(sessionIDs.filter { mirror.loadedMetaByWindow[windowID]?.contains($0) == true })
            }
            pendingQueue.markSessionsDirty(affected)
        case .replaced:
            let vm = window.agentModeViewModel
            let store = vm.sessionIndexStore
            let (activeWorkspaceID, pendingMeta, loadedMeta) = pendingQueue.readMirror {
                ($0.workspaceByWindow[windowID], $0.pendingMetaByWindow[windowID] ?? [], $0.loadedMetaByWindow[windowID] ?? [])
            }
            let validOwner = !vm.isAwaitingWorkspaceAdoption
                && activeWorkspaceID != nil
                && (store.sessionIndexOwner.map { $0.workspaceID == activeWorkspaceID && store.isOwnerCurrent($0) } ?? false)
            guard validOwner else {
                pendingQueue.markSessionsDirty(loadedMeta)
                return
            }
            let index = store.ownerValidatedSessionIndex
            let ready = store.ownerValidatedSessionListCacheReady
            var dirty = Set(loadedMeta.filter { index[$0]?.id != $0 })
            for sessionID in pendingMeta where (ready || index[sessionID] != nil) && index[sessionID]?.id == sessionID {
                dirty.insert(sessionID)
            }
            pendingQueue.markSessionsDirty(dirty)
        }
    }

    // MARK: - Live Value-Summary Capture

    fileprivate func captureLiveWindowAndTabFacts(
        request: SpotlightWindowTabCaptureRequest
    ) -> SpotlightWindowTabCaptureResult {
        guard !isFrozen, hasSettledLaunchRestore else {
            return SpotlightWindowTabCaptureResult(
                refreshedWindowSnapshots: [:],
                fullScansByWindowID: [:],
                specificScansByWindowID: [:]
            )
        }
        var refreshed: [Int: SpotlightWindowTabCaptureResult.RefreshedWindowState] = [:]
        var effective = request.knownWindowSnapshotByWindowID
        for windowID in request.windowsToRefresh {
            guard let reg = registrationsByWindowID[windowID] else { continue }
            let snap = captureEligibleWindowSnapshot(for: reg)
            refreshed[windowID] = .init(snapshot: snap)
            effective[windowID] = snap
        }
        var fullScans: [Int: SpotlightWindowTabCaptureResult.WindowFullScan] = [:]
        for windowID in request.windowsToFullScan {
            guard let reg = registrationsByWindowID[windowID] else { continue }
            fullScans[windowID] = captureFullTabScan(for: reg, windowSnapshot: effective[windowID])
        }
        var specificScans: [Int: SpotlightWindowTabCaptureResult.SpecificTabsScan] = [:]
        for (windowID, tabIDs) in request.tabsToRefresh {
            guard let reg = registrationsByWindowID[windowID] else { continue }
            guard let snap = effective[windowID],
                  let window = reg.window,
                  let ws = window.workspaceManager.activeWorkspace,
                  ws.id == snap.workspaceID,
                  !ws.composeTabsDecodeWasLossy
            else {
                specificScans[windowID] = .init(
                    fallbackFullScan: captureFullTabScan(for: reg, windowSnapshot: effective[windowID]),
                    tabEntriesByTabID: [:]
                )
                continue
            }
            var entries: [UUID: SpotlightWindowTabCaptureResult.SpecificTabResult] = [:]
            for tabID in tabIDs {
                if let tab = window.workspaceManager.modelRoutingTab(workspaceID: ws.id, tabID: tabID),
                   let sid = tab.activeAgentSessionID
                {
                    entries[tabID] = .init(entry: .init(tabID: tab.id, sessionID: sid, workspaceID: ws.id, tabName: tab.name))
                } else {
                    entries[tabID] = .init(entry: nil)
                }
            }
            specificScans[windowID] = .init(fallbackFullScan: nil, tabEntriesByTabID: entries)
        }
        return SpotlightWindowTabCaptureResult(
            refreshedWindowSnapshots: refreshed,
            fullScansByWindowID: fullScans,
            specificScansByWindowID: specificScans
        )
    }

    fileprivate func captureLiveSessionFacts(
        requests: [SpotlightSessionCaptureRequest]
    ) async -> [UUID: SpotlightSessionCaptureFacts] {
        guard !isFrozen, let manager = windowStatesManager else { return [:] }
        let isTerminating = manager.isTerminating
        if isTerminating {
            var terminated: [UUID: SpotlightSessionCaptureFacts] = [:]
            terminated.reserveCapacity(requests.count)
            for req in requests {
                terminated[req.sessionID] = SpotlightSessionCaptureFacts(
                    isPermanentlyDeleted: false,
                    isTerminating: true,
                    hasManagerPreparedRuntime: false,
                    hasConflictingOtherWindow: false,
                    writer: .absent,
                    uniqueWriterOwnerWindowID: nil,
                    candidateFactsByWindowID: [:]
                )
            }
            return terminated
        }

        let runtimeRequests: [AgentSessionRuntimeStore.W25SpotlightSessionRequest] = requests.map { req in
            var scopeByWindowID: [Int: AgentSessionRuntimeStore.Scope] = [:]
            for windowID in req.candidateWindowIDs {
                if let window = registrationsByWindowID[windowID]?.window {
                    scopeByWindowID[windowID] = window.agentModeViewModel.runtimeSessionStore
                }
            }
            return .init(
                sessionID: req.sessionID,
                agreedTabID: req.agreedTabID,
                candidateScopeByWindowID: scopeByWindowID
            )
        }
        let runtimeFactsBySessionID = await manager.agentRuntimeStore.w25CaptureSpotlightRuntimeFacts(
            requests: runtimeRequests,
            deletionRegistry: deletionRegistry
        )
        guard !isFrozen else { return [:] }

        var results: [UUID: SpotlightSessionCaptureFacts] = [:]
        results.reserveCapacity(requests.count)

        for req in requests {
            let sid = req.sessionID
            let runtimeFacts = runtimeFactsBySessionID[sid]
            let isDeleted = runtimeFacts?.isPermanentlyDeleted ?? false
            if isDeleted || manager.isTerminating {
                results[sid] = SpotlightSessionCaptureFacts(
                    isPermanentlyDeleted: isDeleted,
                    isTerminating: manager.isTerminating,
                    hasManagerPreparedRuntime: false,
                    hasConflictingOtherWindow: false,
                    writer: .absent,
                    uniqueWriterOwnerWindowID: nil,
                    candidateFactsByWindowID: [:]
                )
                continue
            }

            var candidateFacts: [Int: SpotlightSessionCaptureFacts.CandidateWindowFact] = [:]
            let candidateSet = Set(req.candidateWindowIDs)

            for windowID in req.candidateWindowIDs {
                guard let window = registrationsByWindowID[windowID]?.window,
                      let ws = window.workspaceManager.activeWorkspace,
                      ws.id == req.agreedWorkspaceID,
                      !ws.composeTabsDecodeWasLossy
                else {
                    candidateFacts[windowID] = SpotlightSessionCaptureFacts.CandidateWindowFact(
                        hasValidUniqueCarrier: false,
                        carrierTabName: nil,
                        hasOwnerValidatedMetadata: false,
                        allowsColdIndexing: false,
                        hasPreparedRuntime: false
                    )
                    continue
                }
                let unique = window.workspaceManager.uniqueSessionCarrier(tabID: req.agreedTabID)
                let carriers = window.workspaceManager.sessionCarriers(sessionIDs: [sid])
                let validCarrier = unique.map {
                    $0.workspaceID == req.agreedWorkspaceID
                        && $0.stashedTabID == nil
                        && $0.tab.id == req.agreedTabID
                        && $0.tab.activeAgentSessionID == sid
                        && !$0.tab.isForegroundAgentDraft
                } == true
                    && carriers.count == 1
                    && carriers[0].workspaceID == req.agreedWorkspaceID
                    && carriers[0].stashedTabID == nil
                    && carriers[0].tab.id == req.agreedTabID
                    && carriers[0].tab.activeAgentSessionID == sid

                let vm = window.agentModeViewModel
                let store = vm.sessionIndexStore
                let validOwner = !vm.isAwaitingWorkspaceAdoption
                    && (store.sessionIndexOwner.map { $0.workspaceID == req.agreedWorkspaceID && store.isOwnerCurrent($0) } ?? false)
                let entry = validOwner ? store.ownerValidatedSessionIndex[sid] : nil
                let hasMetadata = validOwner
                    && (store.ownerValidatedSessionListCacheReady || entry != nil)
                    && entry?.id == sid
                let allowsCold = runtimeFacts?.allowsColdIndexingByWindowID[windowID] ?? true
                let hasPreparedRuntime: Bool = if let prepared = vm.preparedSessionRuntimes {
                    await prepared.hasPreparedRuntime(sid)
                } else {
                    false
                }

                candidateFacts[windowID] = SpotlightSessionCaptureFacts.CandidateWindowFact(
                    hasValidUniqueCarrier: validCarrier,
                    carrierTabName: validCarrier ? unique?.tab.name : nil,
                    hasOwnerValidatedMetadata: hasMetadata,
                    allowsColdIndexing: allowsCold,
                    hasPreparedRuntime: hasPreparedRuntime
                )
            }

            let wsWindows = (windowIDsByActiveWorkspaceID[req.agreedWorkspaceID] ?? []).union(req.activeWorkspaceWindowIDs)
            let conflictingOther = wsWindows.contains { otherID in
                guard !candidateSet.contains(otherID), let other = registrationsByWindowID[otherID]?.window else { return false }
                return other.workspaceManager.activeWorkspace?.composeTabsDecodeWasLossy == true
                    || !other.workspaceManager.sessionCarriers(sessionIDs: [sid], tabIDs: [req.agreedTabID]).isEmpty
            }

            let hasManagerPreparedRuntime = await manager.hasPreparedRuntime(sid)
            results[sid] = SpotlightSessionCaptureFacts(
                isPermanentlyDeleted: false,
                isTerminating: false,
                hasManagerPreparedRuntime: hasManagerPreparedRuntime,
                hasConflictingOtherWindow: conflictingOther,
                writer: runtimeFacts?.writer ?? .absent,
                uniqueWriterOwnerWindowID: runtimeFacts?.uniqueWriterOwnerWindowID,
                candidateFactsByWindowID: candidateFacts
            )
        }
        return results
    }

    fileprivate func syncLiveDeletionObservations(added: Set<UUID>, removed: Set<UUID>) async {
        guard !isFrozen, let manager = windowStatesManager else { return }
        var tokensToCancel: [UUID] = []
        for sid in removed {
            if let token = deletionObservationTokensBySessionID.removeValue(forKey: sid) {
                tokensToCancel.append(token)
            }
        }
        if !tokensToCancel.isEmpty {
            await AgentSessionRuntimeStore.w25CancelSubscriptions(tokensToCancel)
        }
        let toAdd = added.filter { deletionObservationTokensBySessionID[$0] == nil }
        guard !toAdd.isEmpty, !isFrozen else { return }
        let registration = await manager.agentRuntimeStore.w25RegisterSpotlightDeletionObservations(
            sessionIDs: toAdd,
            deletionRegistry: deletionRegistry,
            onDeletion: { [weak self] sid in
                Task { [weak self] in
                    await self?.markDeletedSessionDirty(sid)
                }
            }
        )
        guard !isFrozen else {
            await AgentSessionRuntimeStore.w25CancelSubscriptions(Array(registration.tokenBySessionID.values))
            return
        }
        for (sid, token) in registration.tokenBySessionID {
            deletionObservationTokensBySessionID[sid] = token
        }
        for (sid, writerState) in registration.writerStateBySessionID {
            pendingQueue.seedObservedWriter(writerState, for: sid)
        }
    }

    private func markDeletedSessionDirty(_ sessionID: UUID) {
        guard !isFrozen, hasSettledLaunchRestore else { return }
        pendingQueue.markSessionsDirty([sessionID])
    }

    private func captureCatalogState(for window: WindowState) -> CatalogWindowState {
        let manager = window.workspaceManager
        let activeID = manager.activeWorkspaceID
        let ws = manager.activeWorkspace
        let storagePath = ws.map {
            WorkspaceSessionSidecarMigration.workspaceDirectory(
                for: $0,
                root: AgentSessionDataService.defaultWorkspaceRootURL()
            ).standardizedFileURL.path
        }
        return CatalogWindowState(
            activeWorkspaceID: activeID,
            isAvailable: activeID.map { manager.isWorkspaceAvailableForWindowRestoration($0) } ?? false,
            acceptsMutations: activeID.map { manager.domainWorkspaceHealthByID[$0]?.acceptsMutations != false } ?? false,
            storagePath: storagePath,
            composeTabsDecodeWasLossy: ws?.composeTabsDecodeWasLossy ?? false
        )
    }

    private func captureEligibleWindowSnapshot(for registration: WindowRegistration) -> SpotlightRawWindowSnapshot? {
        guard let manager = windowStatesManager, !manager.isTerminating,
              let window = registration.window, let host = registration.host,
              !window.isClosing, !host.isClosing,
              host.readyState === window,
              window.nsWindow != nil, !window.hasUnfinishedRestoreExecution,
              manager.indexedRegisteredWindow(withID: window.windowID) === window else { return nil }
        let wsManager = window.workspaceManager
        guard wsManager.isInitialized, !wsManager.isSwitchingWorkspace, wsManager.activeWorkspaceSwitch == nil,
              let activeID = wsManager.activeWorkspaceID,
              window.coherentTitlePresentation.workspaceID == activeID,
              let ws = wsManager.activeWorkspace, ws.id == activeID,
              wsManager.isWorkspaceAvailableForWindowRestoration(activeID),
              wsManager.domainWorkspaceHealthByID[activeID]?.acceptsMutations != false else { return nil }
        registration.lastSceneID = window.sceneID
        return SpotlightRawWindowSnapshot(
            windowID: window.windowID,
            sceneID: window.sceneID,
            workspaceID: activeID,
            workspaceDisplayName: window.coherentTitlePresentation.workspaceDisplayName,
            workspaceBaseName: ws.name
        )
    }

    private func captureFullTabScan(
        for registration: WindowRegistration,
        windowSnapshot: SpotlightRawWindowSnapshot?
    ) -> SpotlightWindowTabCaptureResult.WindowFullScan {
        guard let snap = windowSnapshot,
              let window = registration.window,
              let ws = window.workspaceManager.activeWorkspace,
              ws.id == snap.workspaceID
        else {
            return .init(composeTabsDecodeWasLossy: false, workspaceMatchesSnapshot: false, totalTabCount: 0, boundTabs: [])
        }
        guard !ws.composeTabsDecodeWasLossy else {
            return .init(composeTabsDecodeWasLossy: true, workspaceMatchesSnapshot: true, totalTabCount: 0, boundTabs: [])
        }
        let tabs = ws.composeTabs
        let bound = tabs.compactMap { tab -> SpotlightWindowTabCaptureResult.TabEntry? in
            tab.activeAgentSessionID.map { .init(tabID: tab.id, sessionID: $0, workspaceID: ws.id, tabName: tab.name) }
        }
        return .init(composeTabsDecodeWasLossy: false, workspaceMatchesSnapshot: true, totalTabCount: tabs.count, boundTabs: bound)
    }

    private func updateActiveWorkspaceMembership(
        windowID: Int,
        newWorkspaceID: UUID?,
        previous explicitPrevious: UUID? = nil
    ) {
        let previous = explicitPrevious ?? registrationsByWindowID[windowID]?.lastActiveWorkspaceID
        if let previous, previous != newWorkspaceID {
            var members = windowIDsByActiveWorkspaceID[previous] ?? []
            members.remove(windowID)
            windowIDsByActiveWorkspaceID[previous] = members.isEmpty ? nil : members
        }
        registrationsByWindowID[windowID]?.lastActiveWorkspaceID = newWorkspaceID
        if let newWorkspaceID {
            windowIDsByActiveWorkspaceID[newWorkspaceID, default: []].insert(windowID)
        }
    }
}
