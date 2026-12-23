import Foundation
import RepoPromptSecureStorage
import RepoPromptShared

/// The few preferences an import carries, and the second half of publishing it. Files and preferences
/// cannot be committed together, so the receipt holds the values until they have been read back.
enum MinibrainImportPreferences {
    private static let pairKeys = [WindowStatesManager.startupRestorePolicyDefaultsKey, WindowStatesManager.autoRestoreDefaultsKey]
    static let approvedKeys = [AgentOnboardingGate.hasSeenOnboardingKey, SettingKeys.agentModeShowComposeTabsWithoutAgentSessions] + pairKeys

    /// Values from `source` that `destination` does not have. What the destination holds is never replaced.
    /// `keepsExisting` lets the user settle a conflict within the destination by leaving it as it is.
    static func missing(
        from source: [String: Any], in destination: [String: Any], keepsExisting: Bool = false
    ) throws -> [String: MinibrainProfileReceipt.PreferenceValue] {
        var values = normalized(source).filter { destination[$0.key] == nil }
        if pairKeys.contains(where: { destination[$0] != nil }) {
            // Half a pair is still the user's choice. Two halves that disagree are nobody's.
            guard keepsExisting || pairKeys.contains(where: { destination[$0] == nil })
                || RepoPromptApplication.hasCoherentMakeWorkLocalRestorePair(destination)
            else { throw MinibrainImportFailure.preferenceConflict(pairKeys) }
            for key in pairKeys {
                values.removeValue(forKey: key)
            }
        }
        return values
    }

    /// Finishes a published profile, now or after a restart, without reading the source again.
    /// `keepsExisting` lets the user settle a conflict in favor of what the domain already holds.
    static func finish(
        _ locations: AppProfileLocations, store: MakeWorkDefaultsMigration.Store, keepsExisting: Bool = false,
        didWrite: (String) throws -> Void = { _ in }
    ) throws {
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        let (state, domain) = (locations.applicationSupportRoot, locations.preferencesDomain)
        guard let receipt = try MinibrainProfileReceipt.load(from: state, domain: domain) else {
            throw MinibrainProfileReceipt.Failure.missing(state.path)
        }
        guard receipt.phase == .pendingPreferences else { return }
        let pending = receipt.pendingPreferences ?? [:]
        guard receipt.kind == .imported, normalized(pending.mapValues(\.propertyListValue)) == pending else {
            throw MinibrainProfileReceipt.Failure.unreadable(state.appendingPathComponent(MinibrainProfileReceipt.fileName).path)
        }

        let current = try read(domain, store)
        let conflicts = pending.filter { key, value in current[key].map { !value.matches($0) } ?? false }.keys.sorted()
        guard conflicts.isEmpty || keepsExisting else { throw MinibrainImportFailure.preferenceConflict(conflicts) }
        // A pair is settled as a whole, or its two halves could disagree.
        let kept = Set(conflicts).union(conflicts.contains(where: pairKeys.contains) ? pairKeys : [])
        let wanted = pending.filter { !kept.contains($0.key) }
        for (key, value) in wanted.sorted(by: { $0.key < $1.key }) where current[key] == nil {
            store.setValue(key, value.propertyListValue, domain)
            try didWrite(key)
        }
        guard store.synchronize(domain) else { throw MinibrainImportFailure.preferencesUnavailable(domain) }
        let written = try read(domain, store)
        guard wanted.allSatisfy({ key, value in written[key].map(value.matches) == true }) else {
            throw MinibrainImportFailure.preferencesUnavailable(domain)
        }
        try receipt.finishingPreferences().replace(in: state)
    }

    static func read(_ domain: String, _ store: MakeWorkDefaultsMigration.Store) throws -> [String: Any] {
        guard let values = store.readDomain(domain, nil) else { throw MinibrainImportFailure.preferencesUnavailable(domain) }
        return values
    }

    private static func normalized(_ values: [String: Any]) -> [String: MinibrainProfileReceipt.PreferenceValue] {
        guard Set(values.keys).isSubset(of: approvedKeys) else {
            return normalized(values.filter { approvedKeys.contains($0.key) })
        }
        return RepoPromptApplication.normalizeMakeWorkImportValues(values).mapValues { value in
            switch value {
            case let .bool(flag): .bool(flag)
            case let .string(text): .string(text)
            }
        }
    }
}

private extension MinibrainProfileReceipt.PreferenceValue {
    var propertyListValue: Any {
        switch self {
        case let .bool(flag): NSNumber(value: flag)
        case let .string(text): text
        }
    }

    func matches(_ stored: Any) -> Bool {
        MakeWorkDefaultsMigration.propertyListEqual(propertyListValue, stored)
    }
}
