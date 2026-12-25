import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Small `@MainActor` UI holder fed by plain-value pushes from `DelegationScopeRuntime`,
/// `BatchConfirmationCoordinator`, and `AgentSessionLinkRuntimeBridge`.
///
/// Views observe this holder instead of subscribing directly to runtime types, allowing
/// session and link runtimes to move off the main actor without carrying `ObservableObject`
/// or `@Published` state.
@MainActor
final class AgentSessionLinkPresentation: ObservableObject {
    struct ScopeSnapshot: Equatable {
        var availability: DelegationScopeRuntime.Availability
        var authorityUnavailableReason: String?
        var requests: [UUID: DelegationScopeRequest]
        var requestOrder: [UUID]
        var liveScopes: [DomainDelegationScopeRecord]
        var recentScopeEndings: [DelegationScopeRuntime.EndingSummary]
        var endingGranteeByScopeID: [UUID: UUID]
        var sessionWideApprovals: Set<UUID>
        var revision: UInt64
        var lastPersistenceOutcome: DelegationScopeWriteOutcome?
        var persistenceStatusMessage: String?
        var lastContinuityOperationID: UUID?
        var continuityRecoveryOffers: [DelegationScopeRecoveryOffer]
        var continuityRecoveryMessage: String?

        init(
            availability: DelegationScopeRuntime.Availability = .awaitingStore,
            authorityUnavailableReason: String? = nil,
            requests: [UUID: DelegationScopeRequest] = [:],
            requestOrder: [UUID] = [],
            liveScopes: [DomainDelegationScopeRecord] = [],
            recentScopeEndings: [DelegationScopeRuntime.EndingSummary] = [],
            endingGranteeByScopeID: [UUID: UUID] = [:],
            sessionWideApprovals: Set<UUID> = [],
            revision: UInt64 = 0,
            lastPersistenceOutcome: DelegationScopeWriteOutcome? = nil,
            persistenceStatusMessage: String? = nil,
            lastContinuityOperationID: UUID? = nil,
            continuityRecoveryOffers: [DelegationScopeRecoveryOffer] = [],
            continuityRecoveryMessage: String? = nil
        ) {
            self.availability = availability
            self.authorityUnavailableReason = authorityUnavailableReason
            self.requests = requests
            self.requestOrder = requestOrder
            self.liveScopes = liveScopes
            self.recentScopeEndings = recentScopeEndings
            self.endingGranteeByScopeID = endingGranteeByScopeID
            self.sessionWideApprovals = sessionWideApprovals
            self.revision = revision
            self.lastPersistenceOutcome = lastPersistenceOutcome
            self.persistenceStatusMessage = persistenceStatusMessage
            self.lastContinuityOperationID = lastContinuityOperationID
            self.continuityRecoveryOffers = continuityRecoveryOffers
            self.continuityRecoveryMessage = continuityRecoveryMessage
        }
    }

    struct ConfirmationSnapshot: Equatable {
        var confirmations: [UUID: PendingBatchConfirmation]
        var order: [UUID]

        init(
            confirmations: [UUID: PendingBatchConfirmation] = [:],
            order: [UUID] = []
        ) {
            self.confirmations = confirmations
            self.order = order
        }
    }

    struct LinkSnapshot: Equatable {
        var persistencePresentation: AgentSessionOversightPersistencePresentation
        var creatorNames: [UUID: String]
        var isFrozenForTermination: Bool

        init(
            persistencePresentation: AgentSessionOversightPersistencePresentation = .noDurableLayer,
            creatorNames: [UUID: String] = [:],
            isFrozenForTermination: Bool = false
        ) {
            self.persistencePresentation = persistencePresentation
            self.creatorNames = creatorNames
            self.isFrozenForTermination = isFrozenForTermination
        }
    }

    @Published private(set) var scopeSnapshot: ScopeSnapshot
    @Published private(set) var confirmationSnapshot: ConfirmationSnapshot
    @Published private(set) var linkSnapshot: LinkSnapshot

    init(
        scopeSnapshot: ScopeSnapshot = ScopeSnapshot(),
        confirmationSnapshot: ConfirmationSnapshot = ConfirmationSnapshot(),
        linkSnapshot: LinkSnapshot = LinkSnapshot()
    ) {
        self.scopeSnapshot = scopeSnapshot
        self.confirmationSnapshot = confirmationSnapshot
        self.linkSnapshot = linkSnapshot
    }

    func update(scopeSnapshot: ScopeSnapshot) {
        guard self.scopeSnapshot != scopeSnapshot else { return }
        self.scopeSnapshot = scopeSnapshot
    }

    func update(confirmationSnapshot: ConfirmationSnapshot) {
        guard self.confirmationSnapshot != confirmationSnapshot else { return }
        self.confirmationSnapshot = confirmationSnapshot
    }

    func update(linkSnapshot: LinkSnapshot) {
        guard self.linkSnapshot != linkSnapshot else { return }
        self.linkSnapshot = linkSnapshot
    }

    func pendingRequests(forTab tabID: UUID, sessionID: UUID?) -> [DelegationScopeRequest] {
        guard let sessionID else { return [] }
        return scopeSnapshot.requestOrder.compactMap { scopeSnapshot.requests[$0] }.filter {
            $0.requesterTabID == tabID && $0.requesterSessionID == sessionID && $0.state == .pending
        }
    }

    func pendingConfirmations(forTab tabID: UUID, sessionID: UUID) -> [PendingBatchConfirmation] {
        confirmationSnapshot.order.compactMap { confirmationSnapshot.confirmations[$0] }.filter {
            $0.granteeTabID == tabID && $0.granteeSessionID == sessionID && $0.state == .pending
        }
    }

    func activeLiveScopes(at now: Date = Date()) -> [DomainDelegationScopeRecord] {
        guard scopeSnapshot.availability != .terminating else { return [] }
        return scopeSnapshot.liveScopes.filter { record in
            guard record.isActive else { return false }
            if let expiresAt = record.grant.guardrails.expiresAt, expiresAt <= now {
                return false
            }
            return true
        }
    }

    func endingGrantee(for scopeID: UUID) -> UUID? {
        scopeSnapshot.endingGranteeByScopeID[scopeID]
    }
}

extension AgentSessionLinkRuntimeBridge {
    /// Main-actor UI state holder shared with `delegationScopes` for scope/confirmation cards and
    /// link presentation state.
    var presentation: AgentSessionLinkPresentation {
        delegationScopes.presentation
    }

    func publishLinkPresentation() {
        presentation.update(linkSnapshot: AgentSessionLinkPresentation.LinkSnapshot(
            persistencePresentation: persistencePresentation,
            creatorNames: creatorNames.snapshot,
            isFrozenForTermination: isFrozenForTermination
        ))
    }
}
