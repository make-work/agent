import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ACPToolObservationSource: Equatable {
    case tracker
    case provider
}

/// Runtime-owned per-tab cross-source ACP tool invocation correlation state machine and payload predicates.
///
/// Tracks tracker vs. provider invocation IDs, tracker-to-provider aliases and sparse provider placeholders
/// so duplicate tool cards are avoided without
/// coupling correlation logic to `AgentModeViewModel` or UI presentation state.
@AgentSessionActor
package final class ACPToolCorrelationState {
    private var trackerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var providerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var providerInvocationByTrackerInvocationIDByTabID: [UUID: [UUID: UUID]] = [:]
    private var providerPlaceholderInvocationIDsByTabID: [UUID: Set<UUID>] = [:]

    package init() {}

    package func recordTrackerInvocation(_ invocationID: UUID, tabID: UUID) {
        trackerInvocationIDsByTabID[tabID, default: []].insert(invocationID)
    }

    package func recordProviderInvocationSeen(_ invocationID: UUID, tabID: UUID) {
        providerInvocationIDsByTabID[tabID, default: []].insert(invocationID)
    }

    package func recordProviderInvocation(
        _ providerInvocationID: UUID,
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) {
        var mappings = providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        mappings[trackerInvocationID] = providerInvocationID
        providerInvocationByTrackerInvocationIDByTabID[tabID] = mappings
    }

    package func providerInvocation(
        forTrackerInvocationID trackerInvocationID: UUID,
        tabID: UUID
    ) -> UUID? {
        providerInvocationByTrackerInvocationIDByTabID[tabID]?[trackerInvocationID]
    }

    package func recordProviderPlaceholderInvocationIfNeeded(
        _ invocationID: UUID?,
        argsJSON: String?,
        tabID: UUID
    ) {
        guard let invocationID, Self.isPlaceholderToolArgs(argsJSON) else { return }
        var placeholders = providerPlaceholderInvocationIDsByTabID[tabID, default: []]
        placeholders.insert(invocationID)
        providerPlaceholderInvocationIDsByTabID[tabID] = placeholders
    }

    package func removeProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) {
        guard let invocationID,
              var placeholders = providerPlaceholderInvocationIDsByTabID[tabID] else { return }
        placeholders.remove(invocationID)
        providerPlaceholderInvocationIDsByTabID[tabID] = placeholders.isEmpty ? nil : placeholders
    }

    package func isProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) -> Bool {
        guard let invocationID else { return false }
        return providerPlaceholderInvocationIDsByTabID[tabID]?.contains(invocationID) == true
    }

    /// Signatures pair observations, not invocations: two identical calls from
    /// the same source must remain distinct. Aliases stay valid until run reset.
    package func canPairObservation(
        itemInvocationID: UUID?,
        source: ACPToolObservationSource,
        tabID: UUID
    ) -> Bool {
        guard let id = itemInvocationID else { return true }
        let mappings = providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        switch source {
        case .tracker:
            return providerInvocationIDsByTabID[tabID]?.contains(id) == true
                && trackerInvocationIDsByTabID[tabID]?.contains(id) != true
                && !mappings.values.contains(id)
        case .provider:
            return trackerInvocationIDsByTabID[tabID]?.contains(id) == true
                && providerInvocationIDsByTabID[tabID]?.contains(id) != true
                && mappings[id] == nil
        }
    }

    package func reset(for tabID: UUID) {
        providerInvocationByTrackerInvocationIDByTabID[tabID] = nil
        providerPlaceholderInvocationIDsByTabID[tabID] = nil
        trackerInvocationIDsByTabID[tabID] = nil
        providerInvocationIDsByTabID[tabID] = nil
    }

    // MARK: - Pure Payload & Tool Name Predicates

    package nonisolated static func hasNonEmptyPayload(_ payload: String?) -> Bool {
        payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    package nonisolated static func hasAccountableToolPayload(_ payload: String?) -> Bool {
        hasNonEmptyPayload(payload) && !isPlaceholderToolArgs(payload)
    }

    package nonisolated static func isPlaceholderToolArgs(_ payload: String?) -> Bool {
        guard let payload = payload?.trimmingCharacters(in: .whitespacesAndNewlines), !payload.isEmpty else {
            return true
        }
        return canonicalizedJSON(payload) == "{}"
    }

    package nonisolated static func canonicalizedJSON(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard JSONSerialization.isValidJSONObject(object),
              let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let canonical = String(data: canonicalData, encoding: .utf8)
        else {
            return raw
        }
        return canonical
    }
}
