import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime

/// Configurable `AgentSessionLinkEndpointHost` test double shared across oversight lifecycle,
/// persistence transaction, launch coordinator, and presentation-refresh suites.
@AgentSessionActor
final class TestAgentSessionLinkEndpointHost: AgentSessionLinkEndpointHost {
    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    var candidates: [AgentSessionLinkEndpointCandidate] = [] {
        didSet {
            byEndpoint = Dictionary(
                candidates.map { ($0.domainEndpoint, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            bySession = Dictionary(grouping: candidates, by: \.sessionID)
        }
    }

    private var byEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
    private var bySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]

    var descriptors: [AgentSessionLinkComposeTabDescriptor] = []
    var discovery: [AgentSessionLinkDiscoveryState] = []
    var topology: AgentSessionOversightRestoreTopologyState
    var laneCreatorByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]

    var beforeUUIDCensus: ((Set<UUID>) -> Void)?
    var onToolAdvertisementInvalidation: ((UUID) -> Void)?
    var hydrationHandler: ((Set<UUID>) -> Void)?

    var publishedPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:]
    var publishedPropsHistoryByEndpoint: [DomainAgentSessionLinkEndpointIdentity: [AgentMonitorPillProps]] = [:]
    var publishedInventoriesByEndpoint:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
    var publishedPassiveSnapshotsByEndpoint:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:]
    private(set) var publishedPresentations: [AgentSessionOversightPersistencePresentation] = []
    private(set) var hydrationRequests: [Set<UUID>] = []

    private(set) var projectionCount = 0
    private(set) var inventoryPublicationCount = 0
    private(set) var passiveNoticePublicationCount = 0
    private(set) var observationSnapshotCount = 0
    var messageSessions: [DomainAgentSessionLinkEndpointIdentity: AgentTabSession] = [:]
    var excludedFromOverseerMessages: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var statusByEndpoint: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionLinkStatus] = [:]
    var dormantCoverageOverride: AgentSessionDormantCoverage?
    private(set) var dormantCoverageCallCount = 0
    private(set) var discoveryStatesCallCount = 0
    var enforcesPromptInventoryHolds = false
    private var nextPromptHoldToken: UInt64 = 1
    private(set) var activePromptHoldTokensByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UInt64>] = [:]
    private var retractedPromptInventoryByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
    private var committedPromptInventoryByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]

    func agentSessionLinkIsExcludedFromOverseerMessages(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        excludedFromOverseerMessages.contains(endpoint)
            || (messageSessions[endpoint]?.isExcludedFromOverseerMessages ?? false)
    }

    func agentSessionLinkDormantCoverage() -> AgentSessionDormantCoverage? {
        dormantCoverageCallCount += 1
        if let dormantCoverageOverride { return dormantCoverageOverride }
        if case .settledWithDormantShells = topology { return nil }
        return .empty
    }

    private(set) var boundedCandidateVisits = 0
    private(set) var fullCandidateVisits = 0
    private(set) var candidateCallCount = 0
    private(set) var providerTaskRequests = 0

    private let defaultAssistantPreview: String?
    private let defaultVisibleRowCount: Int
    private let transcriptPageFailure: AgentSessionLinkReadUnavailableReason
    private let usesLiveCandidateLiveness: Bool
    private let sendBlockedOutcome: AgentSessionLinkSendTransactionOutcome
    private let compactBlockedOutcome: AgentSessionLinkSendTransactionOutcome

    init(
        topology: AgentSessionOversightRestoreTopologyState = .pending,
        defaultAssistantPreview: String? = nil,
        defaultVisibleRowCount: Int = 0,
        transcriptPageFailure: AgentSessionLinkReadUnavailableReason = .endpointInvalidated,
        usesLiveCandidateLiveness: Bool = false,
        sendBlockedOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.shuttingDown),
        compactBlockedOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.endpointInvalidated)
    ) {
        self.topology = topology
        self.defaultAssistantPreview = defaultAssistantPreview
        self.defaultVisibleRowCount = defaultVisibleRowCount
        self.transcriptPageFailure = transcriptPageFailure
        self.usesLiveCandidateLiveness = usesLiveCandidateLiveness
        self.sendBlockedOutcome = sendBlockedOutcome
        self.compactBlockedOutcome = compactBlockedOutcome
    }

    func agentSessionLinkLaneProvenance(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
        laneCreatorByEndpoint[endpoint]
    }

    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>) {
        hydrationRequests.append(sessionIDs)
        hydrationHandler?(sessionIDs)
    }

    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeLocation _: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        let candidate = byEndpoint[endpoint]
        boundedCandidateVisits += candidate == nil ? 0 : 1
        return candidate
    }

    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>,
        includeLocation _: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
        beforeUUIDCensus?(sessionIDs)
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
            let matches = bySession[id] ?? []
            boundedCandidateVisits += matches.count
            return (id, matches)
        })
    }

    func agentSessionLinkCandidates(includeLocation _: Bool) -> [AgentSessionLinkEndpointCandidate] {
        candidateCallCount += 1
        fullCandidateVisits += candidates.count
        return candidates
    }

    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        descriptors
    }

    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState] {
        discoveryStatesCallCount += 1
        return discovery
    }

    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState {
        topology
    }

    func agentSessionLinkPublishPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    ) {
        publishedPresentations.append(presentation)
    }

    func agentSessionLinkObservationSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot {
        observationSnapshotCount += 1
        let status = statusByEndpoint[candidate.domainEndpoint] ?? .idle
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: defaultAssistantPreview,
            visibleRowCount: defaultVisibleRowCount,
            lastActivityAt: Date(timeIntervalSince1970: 100)
        )
    }

    func agentSessionLinkStatusProjection(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkStatusProjection? {
        AgentSessionLinkStatusProjection(
            status: statusByEndpoint[candidate.domainEndpoint] ?? .idle,
            pendingInteractionKind: nil
        )
    }

    func agentSessionLinkInstallObservation(
        for _: AgentSessionLinkEndpointCandidate,
        onChange _: @escaping @AgentSessionActor () -> Void
    ) -> AgentSessionLinkObservationToken? {
        AgentSessionLinkObservationToken {}
    }

    func agentSessionLinkPublishProjection(
        _ props: AgentMonitorPillProps,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        projectionCount += 1
        publishedPropsByEndpoint[endpoint] = props
        publishedPropsHistoryByEndpoint[endpoint, default: []].append(props)
    }

    func agentSessionLinkPublishPromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        if enforcesPromptInventoryHolds, activePromptHoldTokensByEndpoint[endpoint]?.isEmpty == false {
            return
        }
        inventoryPublicationCount += 1
        publishedInventoriesByEndpoint[endpoint] = inventory
    }

    func agentSessionLinkPublishPassiveStatusNotices(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        passiveNoticePublicationCount += 1
        publishedPassiveSnapshotsByEndpoint[endpoint] = snapshot
    }

    func agentSessionLinkWithholdPromptInventory(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UInt64? {
        guard enforcesPromptInventoryHolds else { return nil }
        let token = nextPromptHoldToken
        nextPromptHoldToken += 1
        if activePromptHoldTokensByEndpoint[endpoint, default: []].isEmpty {
            retractedPromptInventoryByEndpoint[endpoint] = publishedInventoriesByEndpoint.removeValue(forKey: endpoint)
        }
        activePromptHoldTokensByEndpoint[endpoint, default: []].insert(token)
        return token
    }

    func agentSessionLinkReleasePromptInventoryHold(
        _ token: UInt64?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        publishing inventory: AgentSessionLinkPromptInventory?
    ) {
        guard enforcesPromptInventoryHolds, let token else { return }
        guard var outstanding = activePromptHoldTokensByEndpoint[endpoint], outstanding.contains(token) else {
            if let inventory {
                inventoryPublicationCount += 1
                publishedInventoriesByEndpoint[endpoint] = inventory
            }
            return
        }
        outstanding.remove(token)
        if let inventory {
            committedPromptInventoryByEndpoint[endpoint] = inventory
        }
        guard outstanding.isEmpty else {
            activePromptHoldTokensByEndpoint[endpoint] = outstanding
            return
        }
        activePromptHoldTokensByEndpoint.removeValue(forKey: endpoint)
        let retracted = retractedPromptInventoryByEndpoint.removeValue(forKey: endpoint)
        let committed = committedPromptInventoryByEndpoint.removeValue(forKey: endpoint)
        guard let finalValue = committed ?? retracted else { return }
        inventoryPublicationCount += 1
        publishedInventoriesByEndpoint[endpoint] = finalValue
    }

    func agentSessionLinkTranscriptPage(
        for _: AgentSessionLinkEndpointCandidate,
        anchor _: AgentSessionLinkTranscriptAnchor?,
        direction _: AgentSessionLinkReadDirectionInput,
        maxItems _: Int,
        maxOutputBytes _: Int,
        readerSessionID _: UUID?
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        .failure(transcriptPageFailure)
    }

    func agentSessionLinkSendLiveness(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkSendLiveness {
        guard usesLiveCandidateLiveness else {
            return .unavailable
        }
        let live = candidates.map(\.domainEndpoint)
        return AgentSessionLinkSendLiveness(
            observerEndpointIsLive: live.contains(observer),
            targetEndpointIsLive: live.contains(target),
            targetWindowIsClosing: false
        )
    }

    func agentSessionLinkPerformSend(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkSendRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        providerTaskRequests += 1
        return sendBlockedOutcome
    }

    var autoWakeTargetSessionIDsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]

    func agentSessionLinkAutoWakeTargetSessionIDs(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Set<UUID> {
        autoWakeTargetSessionIDsByEndpoint[candidate.domainEndpoint] ?? []
    }

    func agentSessionLinkSetAutoWakeTargetSessionIDs(
        _ targetSessionIDs: Set<UUID>,
        for observer: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        autoWakeTargetSessionIDsByEndpoint[observer] = targetSessionIDs
        return true
    }

    func agentSessionLinkPerformCompact(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkCompactRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        compactBlockedOutcome
    }
}

/// Thread-safe write-failure gate for oversight intent-store tests so setup writes can succeed
/// before failing the specific write under test.
final class TestOversightWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = false
    private var hold: DispatchSemaphore?

    /// Parks the next write on its own thread until `releaseWrites()`.
    func holdWrites() {
        lock.withLock { hold = DispatchSemaphore(value: 0) }
    }

    func releaseWrites() {
        lock.withLock {
            hold?.signal()
            hold = nil
        }
    }

    var failsNextWrites: Bool {
        get { lock.withLock { shouldFail } }
        set { lock.withLock { shouldFail = newValue } }
    }

    func check() throws {
        lock.withLock { hold }?.wait()
        if failsNextWrites {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }
}
