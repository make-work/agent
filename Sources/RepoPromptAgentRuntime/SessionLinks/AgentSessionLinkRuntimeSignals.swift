import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Process-wide hook that lets runtime code notify the app's MCP server layer that catalog
/// advertisements may have changed without coupling `RepoPromptAgentRuntime` to `ServerNetworkManager`.
@AgentSessionActor
package enum AgentRuntimeCatalogAdvertisementSignal {
    package static var onChange: (@Sendable (UUID?) -> Void)?

    package static func didChange(sessionID: UUID? = nil) {
        onChange?(sessionID)
    }
}

/// Hydration finishing, a binding transition completing, MCP control attaching, a task-label policy
/// change, and a deletion transition all change whether a session may be granted — or may keep — an
/// oversight link, and none of them produces a `DomainAgentSessionLinkChangeEvent`. Without this the
/// launch coordinator would have to poll, which is exactly what the design forbids.
///
/// The persistent session ID scopes the lookup, never grants authority. Unscoped changes
/// (such as window closure) require a topology-wide audit.
@AgentSessionActor
package enum AgentSessionLinkCandidateReadinessSignal {
    package static var onChange: ((UUID?) -> Void)?
    package static var onIndependentCandidateCacheInvalidation: (@AgentSessionActor () -> Void)?

    package static func didChange(sessionID: UUID? = nil) {
        AgentRuntimeCatalogAdvertisementSignal.didChange(sessionID: sessionID)
        onIndependentCandidateCacheInvalidation?()
        onChange?(sessionID)
    }
}

// MARK: - Location invalidation sink

/// Process-wide seam for "an authoritative execution-location input changed for endpoints someone
/// may be rendering an Oversee row for".
///
/// Presentation only, in both directions. Nothing here is authority: the handler repaints outbound
/// rows and does nothing else, and the mutation sites that fire it neither know nor care whether a
/// link exists. The closures stay `nil` until a bridge attaches to a live host, so a workspace rename
/// or a global worktree-label edit in a headless context — or in a focused test — never forces
/// domain-runtime composition just to repaint a label.
@AgentSessionActor
package enum AgentSessionLinkLocationInvalidationSink {
    /// Exact target incarnations whose effective location label just changed.
    package static var refreshExactTargets: ((Set<DomainAgentSessionLinkEndpointIdentity>) -> Void)?
    /// Conservative scan for the label inputs that carry no tab identity — a workspace rename or a
    /// global worktree label. `nil` means every observed target incarnation.
    package static var refreshObservedTargets: ((UUID?) -> Void)?

    package static func locationChanged(
        forExactTargetEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        AgentSessionLinkCandidateReadinessSignal.onIndependentCandidateCacheInvalidation?()
        refreshExactTargets?(endpoints)
    }

    package static func locationLabelsChanged(inWorkspace workspaceID: UUID?) {
        AgentSessionLinkCandidateReadinessSignal.onIndependentCandidateCacheInvalidation?()
        refreshObservedTargets?(workspaceID)
    }
}

// MARK: - Invalidation sink

/// Process-wide seam that lets low-level lifecycle code revoke links without importing the bridge.
///
/// It stays `nil` until a bridge attaches to a live host, so unit tests and headless contexts that
/// tear down compose tabs never force domain-runtime composition just to fire a revocation.
///
/// The seam is deliberately `(window, tab)`-scoped rather than session-UUID-scoped. A session UUID
/// can be live in more than one window at once, so escalating one removed tab to a UUID-wide
/// invalidation would revoke a different window's still-valid grants.
@AgentSessionActor
package enum AgentSessionLinkInvalidationSink {
    package static var invalidateBinding: ((Int, UUID, DomainAgentSessionLinkRevocationReason) -> Void)?
    /// Advertisement only — never revocation or a grant. Carries the retired session UUID captured
    /// at the clear, so an in-place replacement cannot redirect it.
    package static var overseerActivationRetired: ((UUID) -> Void)?
    /// A message's row was taken back because no provider got it. Carries the row's ID.
    package static var messageTakenBack: ((UUID) -> Void)?

    /// Revokes only the endpoint incarnations of one exact `(window, tab)` that are no longer live.
    package static func bindingEnded(
        windowID: Int,
        tabID: UUID,
        reason: DomainAgentSessionLinkRevocationReason
    ) {
        invalidateBinding?(windowID, tabID, reason)
    }
}
