import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence

/// How much of the projection tree one refresh pass has to rebuild.
///
/// Status churn on a busy target is by far the highest-frequency event, and it can only change
/// the outbound rows of that target's observers. Rebuilding every projection in every window for
/// each token of streamed output would be quadratic in windows × candidates.
enum AgentSessionLinkProjectionRefreshScope {
    case full
    case sessions(Set<UUID>)

    func merged(with other: AgentSessionLinkProjectionRefreshScope) -> AgentSessionLinkProjectionRefreshScope {
        switch (self, other) {
        case (.full, _), (_, .full):
            .full
        case let (.sessions(lhs), .sessions(rhs)):
            .sessions(lhs.union(rhs))
        }
    }

    var isFull: Bool {
        if case .full = self {
            return true
        }
        return false
    }
}

struct AgentSessionLinkTargetPublicationFrame {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let sourceSequence: UInt64
    let snapshot: DomainAgentSessionObservationSnapshot
    let runFacts: AgentRunQuietFacts?
}

@AgentSessionActor
final class AgentSessionLinkTargetPublicationChain {
    var scheduledFrame: AgentSessionLinkTargetPublicationFrame?

    let endpoint: DomainAgentSessionLinkEndpointIdentity
    var token: AgentSessionLinkObservationToken?
    var tail: Task<Void, Never>?
    /// Monotonic canonical activity for this exact target incarnation.
    var activityHighWater: Date?

    init(endpoint: DomainAgentSessionLinkEndpointIdentity, activityHighWater: Date? = nil) {
        self.endpoint = endpoint
        self.activityHighWater = activityHighWater
    }

    @discardableResult
    func noteActivity(_ date: Date?) -> Date? {
        guard let date else { return activityHighWater }
        if let activityHighWater {
            if date > activityHighWater {
                self.activityHighWater = date
            }
        } else {
            activityHighWater = date
        }
        return activityHighWater
    }
}

/// One observer's acknowledgement watermark for one generation-qualified link.
/// `activityWatermark` is optional because a link can be granted before its target has any valid
/// activity at all. That baseline renders read — there is nothing to have missed — and the first
/// later valid activity is what becomes unread.
struct AgentSessionLinkMonitorSeenRecord: Equatable {
    let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    let activityWatermark: Date?
}

/// Optional exact-incarnation constraints used by Handoff/Fork inheritance and sidebar Add.
///
/// Pasted-ID Add and launch restoration pass no constraints and retain their existing UUID
/// resolution semantics. Exact callers supply both endpoints so duplicate UUID incarnations do
/// not introduce ambiguity and a stale presentation can never mint against a replacement.
/// Only the creator can construct this proof, after the exact new lane's durable first save.
struct AgentSessionLinkLaneCreationActivationBasis: Hashable {
    let activation: AgentSessionOverseerActivation
    let target: DomainAgentSessionLinkEndpointIdentity
    let bindingToken: AgentSessionRestorationBindingToken
}

enum AgentSessionLinkLaneCreationCallerBasis {
    case linked
    case activated(AgentSessionOverseerActivation)
}

struct AgentSessionLinkAddEndpointExpectations: Equatable, Hashable {
    let observer: DomainAgentSessionLinkEndpointIdentity?
    let target: DomainAgentSessionLinkEndpointIdentity?
    /// Sidebar target-management may only extend authority already held by this exact observer.
    /// Other Add callers leave this false so they can still create an observer's first link.
    let requiresExistingOutboundLink: Bool
    /// Only lane creation needs an exact direct relationship, in either direction.
    let requiresExistingDirectLink: Bool
    let laneCreationActivation: AgentSessionLinkLaneCreationActivationBasis?
    /// Delegated (`session_admin`) Adds carry the caller's live scope authority through the
    /// transaction; see `AgentSessionLinkDelegatedAddAuthorization`.
    let delegatedAuthorization: AgentSessionLinkDelegatedAddAuthorization?

    init(
        observer: DomainAgentSessionLinkEndpointIdentity?,
        target: DomainAgentSessionLinkEndpointIdentity?,
        requiresExistingOutboundLink: Bool = false,
        requiresExistingDirectLink: Bool = false,
        laneCreationActivation: AgentSessionLinkLaneCreationActivationBasis? = nil,
        delegatedAuthorization: AgentSessionLinkDelegatedAddAuthorization? = nil
    ) {
        self.observer = observer
        self.target = target
        self.requiresExistingOutboundLink = requiresExistingOutboundLink
        self.requiresExistingDirectLink = requiresExistingDirectLink
        self.laneCreationActivation = laneCreationActivation
        self.delegatedAuthorization = delegatedAuthorization
    }

    var isEmpty: Bool {
        observer == nil && target == nil
    }

    /// Caller authority that can end while the transaction is suspended, and so is re-proved at
    /// the durable insert, around reservation, and around activation — not only up front.
    var requiresLiveRecheck: Bool {
        laneCreationActivation != nil || delegatedAuthorization != nil
    }

    /// Nothing the user agreed to still supports this Add, so shutdown must not keep its fresh row.
    @AgentSessionActor var confirmationWaiverEnded: Bool {
        guard let delegatedAuthorization, delegatedAuthorization.waivesConfirmation else { return false }
        return !delegatedAuthorization.isCurrent
    }

    func matches(
        observer actualObserver: DomainAgentSessionLinkEndpointIdentity,
        target actualTarget: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        (observer == nil || observer == actualObserver)
            && (target == nil || target == actualTarget)
    }
}

/// Identifies one attempt to establish a durable pair under one durable token.
///
/// Keyed by token, not by pair: a Stop followed immediately by a re-add produces token A and
/// token B for the same pair, and a task table keyed by pair alone would let the re-add join —
/// and then be settled or compensated by — the retiring attempt.
struct AgentSessionLinkEstablishmentKey: Hashable {
    let pair: AgentSessionOversightIntent
    /// `nil` when no durable layer is installed. Concurrent callers with the same exact endpoint
    /// constraints still join, which is the same linearization pair keying would give, without
    /// pretending a token exists. A constrained inheritance attempt never joins an unconstrained
    /// manual/restoration attempt whose valid incarnation could differ.
    let token: AgentSessionOversightIntentToken?
    let expectedEndpoints: AgentSessionLinkAddEndpointExpectations
}

/// What one reservation or grant reference belongs to.
///
/// Bookkeeping only: it never authorizes anything. Its purpose is to let a Stop, compensation, or
/// lifecycle owner identify *its own* token before removing durable state, so a stale owner
/// cannot delete an intent a newer token reasserted.
struct AgentSessionLinkReferenceBookkeeping: Equatable {
    let pair: AgentSessionOversightIntent
    let token: AgentSessionOversightIntentToken?
    /// The pair's assertion generation this reference belongs to.
    ///
    /// The token alone is not enough. An idempotent re-add of an existing pair deliberately
    /// *reuses* it, so a lifecycle owner suspended on an authority hop would resume holding a
    /// token that is still current and delete the intent the user reasserted in the meantime.
    /// The generation is what makes that owner compare out.
    let assertionGeneration: UInt64?
    let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    enum Restoration: Equatable {
        case establishing(UUID?)
        case active
    }

    var restoration: Restoration?
}

enum AgentSessionLinkIntentContinuityLookup {
    /// No durable layer is installed in this process.
    case noDurableLayer
    case available(AgentSessionOversightIntentStore)
}

/// One pair-exclusive durable retirement in flight.
///
/// Identified so the lane can release itself *before* its task finishes: a waiter that resumes to
/// find its own lane still installed would otherwise have no way to tell "the release is queued
/// behind me" from "a newer lane took over", which is what made the old bounded spin necessary.
struct AgentSessionLinkPairRetirementLane {
    let id: UUID
    let task: Task<Void, Never>
}

/// One complete Add or restoration transaction for a semantic UUID pair.
///
/// Durable intent is pair-keyed, while authority grants are exact-endpoint-keyed. Serializing the
/// complete transaction prevents two incarnations of the same UUID pair from
/// activating sibling grants against one durable token.
struct AgentSessionLinkPairEstablishmentLane {
    let id: UUID
    let task: Task<Void, Never>
}

/// One-shot gate shared by transaction settlement and its cancellation/deadline branch.
///
/// Actor-confined, so the single-resume guarantee is a plain flag rather than a lock, and the
/// losing branch is abandoned rather than awaited.
@AgentSessionActor
final class AgentSessionLinkTransactionSettlementGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    init(_ continuation: CheckedContinuation<Bool, Never>? = nil) {
        self.continuation = continuation
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func finish(_ completed: Bool) {
        guard result == nil else { return }
        result = completed
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: completed)
    }
}
