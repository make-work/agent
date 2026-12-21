import CoreFoundation
import Foundation

package struct BundleIdentityDefaultsMigrationReport: Equatable {
    package enum Outcome: String {
        case skipped
        case alreadyCompleted = "already-completed"
        case migrated
        case verificationFailed = "verification-failed"
    }

    package let outcome: Outcome
    package let copiedKeyCount: Int
    package let preservedKeyCount: Int
}

/// Copies missing legacy application preferences to the successor bundle ID once.
/// Existing successor values always win, including Sparkle and window-state values.
package enum BundleIdentityDefaultsMigration {
    package static let completionMarker = "RepoPromptIdentityDefaultsMigrationV1Completed"

    package static func migrateIfNeeded(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        legacyDomainName: String = RuntimeCodeSigningPolicy.developerIDBundleIdentifier,
        successorDomainName: String = RuntimeCodeSigningPolicy.successorDeveloperIDBundleIdentifier
    ) -> BundleIdentityDefaultsMigrationReport {
        guard bundleIdentifier == RuntimeCodeSigningPolicy.successorDeveloperIDBundleIdentifier else {
            return BundleIdentityDefaultsMigrationReport(
                outcome: .skipped,
                copiedKeyCount: 0,
                preservedKeyCount: 0
            )
        }

        let successor = successorDomainName as CFString
        let successorDomain = readDomain(successor)
        let preservedKeyCount = successorDomain.keys.count(where: { $0 != completionMarker })
        if successorDomain[completionMarker] as? Bool == true {
            return BundleIdentityDefaultsMigrationReport(
                outcome: .alreadyCompleted,
                copiedKeyCount: 0,
                preservedKeyCount: preservedKeyCount
            )
        }

        let missingValues = readDomain(legacyDomainName as CFString).filter {
            $0.key != completionMarker && successorDomain[$0.key] == nil
        }
        let failure = BundleIdentityDefaultsMigrationReport(
            outcome: .verificationFailed,
            copiedKeyCount: missingValues.count,
            preservedKeyCount: preservedKeyCount
        )

        // Replacing the active application domain can clear it if the bulk replacement fails.
        // Apply only missing keys to the exact domain and commit them before publishing completion.
        if !missingValues.isEmpty {
            // Bulk writes can reject long legacy SwiftUI window-frame names or leave values
            // readable only in the process cache. Set each value directly.
            for (key, value) in missingValues {
                CFPreferencesSetValue(key as CFString, value as CFPropertyList, successor, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            guard synchronize(successor) else { return failure }
            let persisted = readDomain(successor)
            let copied = persisted.filter { missingValues[$0.key] != nil }
            guard NSDictionary(dictionary: missingValues).isEqual(to: copied) else { return failure }
        }

        let marker = completionMarker as CFString
        CFPreferencesSetValue(marker, kCFBooleanTrue, successor, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard synchronize(successor), readDomain(successor)[completionMarker] as? Bool == true else {
            CFPreferencesSetValue(marker, nil, successor, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            _ = synchronize(successor)
            return failure
        }

        return BundleIdentityDefaultsMigrationReport(
            outcome: .migrated,
            copiedKeyCount: missingValues.count,
            preservedKeyCount: preservedKeyCount
        )
    }

    private static func readDomain(_ name: CFString) -> [String: Any] {
        CFPreferencesCopyMultiple(nil, name, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
    }

    private static func synchronize(_ name: CFString) -> Bool {
        CFPreferencesSynchronize(name, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

/// First-launch preference transfer from RepoPrompt CE (`com.repoprompt.ce`) into
/// Make Work Agent (`dev.minibrain.agent`) with strict existing-user no-op semantics,
/// crash-safe `pending -> ready -> done` staging, and `declined` opt-out.
package enum MakeWorkDefaultsMigration {
    package static let markerKey = "MakeWorkRPCEReopenMigrationV1"
    package static let sourceDomainName = RuntimeCodeSigningPolicy.successorDeveloperIDBundleIdentifier
    package static let destinationDomainName = RuntimeCodeSigningPolicy.makeWorkBundleIdentifier

    private enum MarkerState {
        static let pendingPhase = "pending"
        static let ready = "ready"
        static let done = "done"
        static let declined = "declined"
    }

    package enum PreferenceValue: Equatable {
        case bool(Bool)
        case string(String)

        fileprivate var propertyListObject: Any {
            switch self {
            case let .bool(flag):
                NSNumber(value: flag)
            case let .string(text):
                text
            }
        }
    }

    package enum Stage: String, Equatable {
        case readDestination = "read-destination"
        case readSource = "read-source"
        case stagePending = "stage-pending"
        case validatePending = "validate-pending"
        case publishValues = "publish-values"
        case verifyPublished = "verify-published"
        case markReady = "mark-ready"
    }

    package enum FailureReason: Equatable {
        case readFailed
        case syncFailed
        case verificationFailed
        case malformedPending
        case destinationConflict
    }

    package struct Failure: Equatable {
        package let stage: Stage
        package let reason: FailureReason
        package let keys: [String]

        package init(stage: Stage, reason: FailureReason, keys: [String]) {
            self.stage = stage
            self.reason = reason
            self.keys = keys
        }
    }

    package enum PreparationResult {
        case normal
        case inspectionDue(acknowledge: @Sendable () -> Bool)
        case protectedChooser
        case failed(Failure, decline: () -> Bool)
    }

    package struct Store {
        package var readDomain: @Sendable (_ domain: String, _ keys: [String]?) -> [String: Any]?
        package var setValue: @Sendable (_ key: String, _ value: Any?, _ domain: String) -> Void
        package var synchronize: @Sendable (_ domain: String) -> Bool

        package init(
            readDomain: @escaping @Sendable (_ domain: String, _ keys: [String]?) -> [String: Any]?,
            setValue: @escaping @Sendable (_ key: String, _ value: Any?, _ domain: String) -> Void,
            synchronize: @escaping @Sendable (_ domain: String) -> Bool
        ) {
            self.readDomain = readDomain
            self.setValue = setValue
            self.synchronize = synchronize
        }

        package static let live = Store(
            readDomain: { domain, keys in
                let cfKeys = keys.map { $0 as CFArray }
                return CFPreferencesCopyMultiple(
                    cfKeys,
                    domain as CFString,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                ) as? [String: Any]
            },
            setValue: { key, value, domain in
                CFPreferencesSetValue(
                    key as CFString,
                    value.map { $0 as CFPropertyList },
                    domain as CFString,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                )
            },
            synchronize: { domain in
                CFPreferencesSynchronize(
                    domain as CFString,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                )
            }
        )
    }

    package final class RetryState {
        fileprivate var ownership: MarkerOwnership?

        package init() {}
    }

    fileprivate enum MarkerOwnership {
        case unobserved
        case emptyDestination
        case emptyOrReady
        case emptyOrStaged([String: Any])
        case exactMarker(Any, stagedValues: [String: PreferenceValue])
        case exactMarkerOrReady(Any, stagedValues: [String: PreferenceValue])

        func allowsPending(_ pendingDict: [String: Any]) -> Bool {
            switch self {
            case .unobserved:
                true
            case .emptyDestination, .emptyOrReady:
                false
            case let .emptyOrStaged(expected):
                propertyListEqual(pendingDict, expected)
            case let .exactMarker(expected, _), let .exactMarkerOrReady(expected, _):
                propertyListEqual(pendingDict, expected)
            }
        }
        func allowsReady(_ destination: [String: Any]) -> Bool {
            switch self {
            case .unobserved:
                true
            case .emptyDestination, .emptyOrStaged, .exactMarker:
                false
            case .emptyOrReady:
                destination.count == 1 && destination[markerKey] as? String == MarkerState.ready
            case let .exactMarkerOrReady(_, stagedValues):
                destination[markerKey] as? String == MarkerState.ready
                    && matchesExactStagedDomain(destination, stagedValues: stagedValues)
            }
        }
    }

    private enum PropertyListSnapshot: Equatable, Sendable {
        case bool(Bool)
        case int(Int64)
        case uint(UInt64)
        case double(Double)
        case string(String)
        case data(Data)
        case date(Date)
        case array([PropertyListSnapshot])
        case dictionary([String: PropertyListSnapshot])

        init?(_ raw: Any) {
            if let bool = exactBool(raw) {
                self = .bool(bool)
            } else if let number = raw as? NSNumber {
                if CFNumberIsFloatType(number) {
                    self = .double(number.doubleValue)
                } else if number.compare(NSNumber(value: Int64.max)) == .orderedDescending {
                    self = .uint(number.uint64Value)
                } else {
                    self = .int(number.int64Value)
                }
            } else if let string = raw as? String {
                self = .string(string)
            } else if let data = raw as? Data {
                self = .data(data)
            } else if let date = raw as? Date {
                self = .date(date)
            } else if let array = raw as? [Any] {
                let items = array.compactMap(Self.init)
                guard items.count == array.count else { return nil }
                self = .array(items)
            } else if let dict = raw as? [String: Any] {
                let entries = dict.compactMapValues(Self.init)
                guard entries.count == dict.count else { return nil }
                self = .dictionary(entries)
            } else {
                return nil
            }
        }
    }

    private static func captureEligibleProfile(
        from domain: [String: Any],
        keys: [String]
    ) -> [String: PropertyListSnapshot]? {
        var snapshot: [String: PropertyListSnapshot] = [:]
        for key in keys {
            guard let raw = domain[key] else { continue }
            guard let value = PropertyListSnapshot(raw) else { return nil }
            snapshot[key] = value
        }
        return snapshot
    }

    private struct Context {
        let destinationDomainName: String
        let eligibleKeys: [String]
        let retryState: RetryState?
        let store: Store

        func fail(
            _ stage: Stage,
            _ reason: FailureReason,
            keys: [String],
            ownership: MarkerOwnership
        ) -> PreparationResult {
            retryState?.ownership = ownership
            let domain = destinationDomainName
            let targetStore = store
            return .failed(
                Failure(stage: stage, reason: reason, keys: keys),
                decline: { attemptDecline(ownership: ownership, destinationDomainName: domain, store: targetStore) }
            )
        }

        func makeAcknowledgment(expectedProfile: [String: Any]) -> @Sendable () -> Bool {
            let domain = destinationDomainName
            let trackedKeys = eligibleKeys
            let keysToCheck = [markerKey] + trackedKeys
            guard let expected = captureEligibleProfile(from: expectedProfile, keys: trackedKeys) else {
                return { false }
            }
            let targetStore = store
            return {
                guard let current = targetStore.readDomain(domain, keysToCheck),
                      current[markerKey] as? String == MarkerState.ready,
                      captureEligibleProfile(from: current, keys: trackedKeys) == expected
                else { return false }
                targetStore.setValue(markerKey, MarkerState.done, domain)
                guard targetStore.synchronize(domain),
                      let verified = targetStore.readDomain(domain, [markerKey]),
                      verified[markerKey] as? String == MarkerState.done
                else { return false }
                return true
            }
        }
    }

    package static func exactBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    package static func propertyListEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        guard let lhsSnapshot = PropertyListSnapshot(lhs),
              let rhsSnapshot = PropertyListSnapshot(rhs)
        else { return false }
        return lhsSnapshot == rhsSnapshot
    }

    package static func prepare(
        bundleIdentifier: String?,
        isAdmittedBuild: Bool = true,
        isMakeWorkSigned: () -> Bool,
        sourceDomainName: String = Self.sourceDomainName,
        destinationDomainName: String = Self.destinationDomainName,
        eligibleKeys: [String],
        normalize: ([String: Any]) -> [String: PreferenceValue],
        isLocalRestorePairCoherent: ([String: Any]) -> Bool,
        isRetry: Bool = false,
        retryState: RetryState? = nil,
        store: Store = .live
    ) -> PreparationResult {
        guard isAdmittedBuild,
              bundleIdentifier == RuntimeCodeSigningPolicy.makeWorkBundleIdentifier,
              isMakeWorkSigned()
        else { return .normal }

        if !isRetry {
            retryState?.ownership = nil
        }
        let priorOwnership = isRetry ? (retryState?.ownership ?? .emptyDestination) : .unobserved
        let context = Context(
            destinationDomainName: destinationDomainName,
            eligibleKeys: eligibleKeys,
            retryState: retryState,
            store: store
        )

        if isRetry, !store.synchronize(destinationDomainName) {
            return context.fail(.readDestination, .syncFailed, keys: [markerKey], ownership: priorOwnership)
        }
        guard let destination = store.readDomain(destinationDomainName, nil) else {
            return context.fail(.readDestination, .readFailed, keys: [markerKey], ownership: priorOwnership)
        }
        if !destination.isEmpty {
            return handleNonEmptyDestination(
                destination,
                priorOwnership: priorOwnership,
                normalize: normalize,
                isLocalRestorePairCoherent: isLocalRestorePairCoherent,
                context: context
            )
        }

        guard let sourceValues = store.readDomain(sourceDomainName, eligibleKeys) else {
            return context.fail(.readSource, .readFailed, keys: eligibleKeys, ownership: .emptyDestination)
        }
        let allowedKeySet = Set(eligibleKeys)
        let normalized = normalize(sourceValues.filter { allowedKeySet.contains($0.key) })

        // Recheck destination emptiness immediately before the first write.
        guard let rechecked = store.readDomain(destinationDomainName, nil) else {
            return context.fail(.readDestination, .readFailed, keys: [markerKey], ownership: .emptyDestination)
        }
        if !rechecked.isEmpty {
            return handleNonEmptyDestination(
                rechecked,
                priorOwnership: .emptyDestination,
                normalize: normalize,
                isLocalRestorePairCoherent: isLocalRestorePairCoherent,
                context: context
            )
        }
        if normalized.isEmpty {
            return markReady(ownership: .emptyOrReady, context: context)
        }

        let pendingRecord: [String: Any] = [
            "phase": MarkerState.pendingPhase,
            "values": normalized.mapValues(\.propertyListObject)
        ]
        store.setValue(markerKey, pendingRecord, destinationDomainName)
        guard store.synchronize(destinationDomainName) else {
            return context.fail(.stagePending, .syncFailed, keys: [markerKey], ownership: .emptyOrStaged(pendingRecord))
        }
        guard let stagedDestination = store.readDomain(destinationDomainName, nil),
              let persistedMarker = stagedDestination[markerKey],
              propertyListEqual(persistedMarker, pendingRecord)
        else {
            return context.fail(.stagePending, .verificationFailed, keys: [markerKey], ownership: .emptyOrStaged(pendingRecord))
        }

        return publishAndVerify(
            values: normalized,
            observedPendingMarker: pendingRecord,
            destination: stagedDestination,
            context: context
        )
    }

    private static func handleNonEmptyDestination(
        _ destination: [String: Any],
        priorOwnership: MarkerOwnership,
        normalize: ([String: Any]) -> [String: PreferenceValue],
        isLocalRestorePairCoherent: ([String: Any]) -> Bool,
        context: Context
    ) -> PreparationResult {
        if let markerString = destination[markerKey] as? String {
            switch markerString {
            case MarkerState.done:
                return .normal
            case MarkerState.ready:
                guard priorOwnership.allowsReady(destination) else {
                    return context.fail(
                        .readDestination,
                        .destinationConflict,
                        keys: [markerKey],
                        ownership: priorOwnership
                    )
                }
                return .inspectionDue(acknowledge: context.makeAcknowledgment(expectedProfile: destination))
            case MarkerState.declined:
                return isLocalRestorePairCoherent(destination) ? .normal : .protectedChooser
            default:
                return .normal
            }
        }

        if let pendingDict = destination[markerKey] as? [String: Any],
           pendingDict["phase"] as? String == MarkerState.pendingPhase
        {
            guard priorOwnership.allowsPending(pendingDict) else {
                return context.fail(
                    .readDestination,
                    .destinationConflict,
                    keys: [markerKey],
                    ownership: priorOwnership
                )
            }
            guard let stagedValues = validatedPendingValues(from: pendingDict, normalize: normalize, context: context) else {
                return context.fail(
                    .validatePending,
                    .malformedPending,
                    keys: [markerKey],
                    ownership: .exactMarker(pendingDict, stagedValues: [:])
                )
            }
            return publishAndVerify(
                values: stagedValues,
                observedPendingMarker: pendingDict,
                destination: destination,
                context: context
            )
        }

        return .normal
    }

    private static func validatedPendingValues(
        from pendingDict: [String: Any],
        normalize: ([String: Any]) -> [String: PreferenceValue],
        context: Context
    ) -> [String: PreferenceValue]? {
        guard pendingDict.count == 2,
              pendingDict["phase"] as? String == MarkerState.pendingPhase,
              let rawValues = pendingDict["values"] as? [String: Any],
              !rawValues.isEmpty
        else { return nil }

        let allowedKeys = Set(context.eligibleKeys)
        var decoded: [String: PreferenceValue] = [:]
        decoded.reserveCapacity(rawValues.count)
        for (key, rawValue) in rawValues {
            guard allowedKeys.contains(key), let typed = preferenceValue(from: rawValue) else { return nil }
            decoded[key] = typed
        }

        let normalized = normalize(rawValues)
        return !normalized.isEmpty && normalized == decoded ? decoded : nil
    }

    private static func publishAndVerify(
        values: [String: PreferenceValue],
        observedPendingMarker: Any,
        destination: [String: Any],
        context: Context
    ) -> PreparationResult {
        let domain = context.destinationDomainName
        let ownership = MarkerOwnership.exactMarker(observedPendingMarker, stagedValues: values)
        let orderedKeys = context.eligibleKeys.filter { values[$0] != nil }
        var missingKeys: [String] = []
        var conflictingKeys: [String] = []
        for key in orderedKeys {
            guard let expected = values[key] else { continue }
            if let existing = destination[key] {
                if preferenceValue(from: existing) != expected { conflictingKeys.append(key) }
            } else {
                missingKeys.append(key)
            }
        }
        guard conflictingKeys.isEmpty else {
            return context.fail(.publishValues, .destinationConflict, keys: conflictingKeys, ownership: ownership)
        }

        if !missingKeys.isEmpty {
            for key in missingKeys {
                guard let expected = values[key] else { continue }
                context.store.setValue(key, expected.propertyListObject, domain)
            }
            guard context.store.synchronize(domain) else {
                return context.fail(.publishValues, .syncFailed, keys: missingKeys, ownership: ownership)
            }
        }

        guard let verifiedDestination = context.store.readDomain(domain, nil) else {
            return context.fail(.verifyPublished, .readFailed, keys: orderedKeys, ownership: ownership)
        }
        guard let currentMarker = verifiedDestination[markerKey],
              propertyListEqual(currentMarker, observedPendingMarker)
        else {
            return context.fail(.verifyPublished, .destinationConflict, keys: [markerKey], ownership: ownership)
        }
        let mismatchedKeys = orderedKeys.filter { key in
            guard let expected = values[key], let actual = verifiedDestination[key] else { return true }
            return preferenceValue(from: actual) != expected
        }
        guard mismatchedKeys.isEmpty else {
            return context.fail(.verifyPublished, .verificationFailed, keys: mismatchedKeys, ownership: ownership)
        }

        return markReady(ownership: .exactMarkerOrReady(observedPendingMarker, stagedValues: values), context: context)
    }

    private static func markReady(
        ownership: MarkerOwnership,
        context: Context
    ) -> PreparationResult {
        let domain = context.destinationDomainName
        context.store.setValue(markerKey, MarkerState.ready, domain)
        guard context.store.synchronize(domain) else {
            return context.fail(.markReady, .syncFailed, keys: [markerKey], ownership: ownership)
        }
        guard let persisted = context.store.readDomain(domain, nil),
              persisted[markerKey] as? String == MarkerState.ready,
              ownership.allowsReady(persisted)
        else {
            return context.fail(.markReady, .verificationFailed, keys: [markerKey], ownership: ownership)
        }
        return .inspectionDue(acknowledge: context.makeAcknowledgment(expectedProfile: persisted))
    }

    private static func matchesExactStagedDomain(
        _ current: [String: Any],
        stagedValues: [String: PreferenceValue]
    ) -> Bool {
        guard !stagedValues.isEmpty, current.count == stagedValues.count + 1 else { return false }
        return stagedValues.allSatisfy { key, expected in
            current[key].map { propertyListEqual($0, expected.propertyListObject) } ?? false
        }
    }

    private static func attemptDecline(
        ownership: MarkerOwnership,
        destinationDomainName: String,
        store: Store
    ) -> Bool {
        guard let current = store.readDomain(destinationDomainName, nil) else { return false }
        let stagedValuesToClean: [String: PreferenceValue]
        switch ownership {
        case .unobserved, .emptyDestination:
            guard current.isEmpty else { return false }
            stagedValuesToClean = [:]
        case .emptyOrReady:
            guard current.isEmpty || (current.count == 1 && current[markerKey] as? String == MarkerState.ready) else {
                return false
            }
            stagedValuesToClean = [:]
        case let .emptyOrStaged(staged):
            guard current.isEmpty
                || (current.count == 1 && (current[markerKey].map { propertyListEqual($0, staged) } ?? false))
            else { return false }
            stagedValuesToClean = [:]
        case let .exactMarker(expected, stagedValues):
            guard current[markerKey].map({ propertyListEqual($0, expected) }) == true else { return false }
            stagedValuesToClean = stagedValues
        case let .exactMarkerOrReady(expected, stagedValues):
            if current[markerKey].map({ propertyListEqual($0, expected) }) == true {
                stagedValuesToClean = stagedValues
            } else if current[markerKey] as? String == MarkerState.ready,
                      matchesExactStagedDomain(current, stagedValues: stagedValues)
            {
                stagedValuesToClean = stagedValues
            } else {
                return false
            }
        }

        // Remove only keys whose current value still equals this migration's staged value;
        // never delete unrelated or externally modified preferences.
        let keysToRemove = stagedValuesToClean.keys.sorted().filter { key in
            guard let expected = stagedValuesToClean[key],
                  let existing = current[key]
            else { return false }
            return propertyListEqual(existing, expected.propertyListObject)
        }
        for key in keysToRemove {
            store.setValue(key, nil, destinationDomainName)
        }
        store.setValue(markerKey, MarkerState.declined, destinationDomainName)
        guard store.synchronize(destinationDomainName),
              let verified = store.readDomain(destinationDomainName, [markerKey] + keysToRemove),
              verified[markerKey] as? String == MarkerState.declined,
              keysToRemove.allSatisfy({ verified[$0] == nil })
        else { return false }
        return true
    }

    private static func preferenceValue(from raw: Any) -> PreferenceValue? {
        if let bool = exactBool(raw) { return .bool(bool) }
        if let string = raw as? String { return .string(string) }
        return nil
    }
}
