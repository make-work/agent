import Foundation
import RepoPromptAIContracts

package final class AgentCodexModelRegistry {
    /// App storage and option policy stay authoritative; assembling these operations is pure.
    package struct Dependencies {
        let currentLocale: () -> Locale
        package let canonicalRecords: ([CodexAppServerClient.RemoteModel]) -> [CodexDynamicModelRecord]
        package let save: ([CodexAppServerClient.RemoteModel]) -> Void
        package let load: () -> [CodexDynamicModelRecord]
        package let storedOptions: ([CodexDynamicModelRecord]) -> [AgentModelOption]
        /// (dynamicOptions, staticOptions, records) — the records snapshot that produced
        /// `dynamicOptions`; the whole projection must consult only this snapshot.
        package let resolveOptions: ([AgentModelOption], [AgentModelOption], [CodexDynamicModelRecord]) -> [AgentModelOption]

        package init(
            currentLocale: @escaping () -> Locale = { .current },
            canonicalRecords: @escaping ([CodexAppServerClient.RemoteModel]) -> [CodexDynamicModelRecord],
            save: @escaping ([CodexAppServerClient.RemoteModel]) -> Void,
            load: @escaping () -> [CodexDynamicModelRecord],
            storedOptions: @escaping ([CodexDynamicModelRecord]) -> [AgentModelOption],
            resolveOptions: @escaping ([AgentModelOption], [AgentModelOption], [CodexDynamicModelRecord]) -> [AgentModelOption]
        ) {
            self.currentLocale = currentLocale
            self.canonicalRecords = canonicalRecords
            self.save = save
            self.load = load
            self.storedOptions = storedOptions
            self.resolveOptions = resolveOptions
        }
    }

    private let dependencies: Dependencies
    private let invalidate: () -> Void
    private let lock = NSLock()
    private var liveModels: [CodexAppServerClient.RemoteModel] = []
    private var liveModelSignature: [CodexDynamicModelRecord] = []
    private var liveRecordsByKey: [String: CodexDynamicModelRecord] = [:]
    private var lastPreferred: (models: [CodexAppServerClient.RemoteModel], locale: Locale, records: [CodexDynamicModelRecord])?
    private struct OptionsCacheEntry {
        let records: [CodexDynamicModelRecord]
        let locale: Locale
        let dynamicOptions: [AgentModelOption]
        let staticOptions: [AgentModelOption]
        let resolved: [AgentModelOption]
    }

    /// Preferred, live, and persisted model lists can differ. Keep a few exact
    /// input snapshots rather than treating the most recent sort as universal.
    private var cachedOptions: [OptionsCacheEntry] = []

    package init(dependencies: Dependencies, invalidate: @escaping () -> Void) {
        self.dependencies = dependencies
        self.invalidate = invalidate
    }

    @discardableResult
    package func updateLiveModels(_ models: [CodexAppServerClient.RemoteModel]) -> Bool {
        let signature = dependencies.canonicalRecords(models)
        let normalized = remoteModels(from: signature)

        lock.lock()
        let didChange = signature != liveModelSignature
        if didChange {
            liveModels = normalized
            liveModelSignature = signature
            liveRecordsByKey = Dictionary(signature.lazy.map { (CodexModelIdentity.key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        }
        lock.unlock()

        guard didChange else { return false }
        invalidate()
        dependencies.save(normalized)
        return true
    }

    package func currentLiveModels() -> [CodexAppServerClient.RemoteModel] {
        lock.lock()
        defer { lock.unlock() }
        return liveModels
    }

    private func liveRecords(preferred: [CodexAppServerClient.RemoteModel]?, locale: Locale) -> [CodexDynamicModelRecord] {
        guard let preferred else { return lock.withLock { liveModelSignature } }
        if let cached = lock.withLock({ lastPreferred }), cached.locale == locale, cached.models == preferred { return cached.records }
        let records = dependencies.canonicalRecords(preferred)
        lock.withLock { lastPreferred = (preferred, locale, records) }
        return records
    }

    /// The picker and Map projection use only live discovery. A write can additionally
    /// consult persisted discovery when there is no live catalog.
    package func inputModalities(for raw: String, cachedOnly: Bool = false) -> [String]? {
        let live = lock.withLock { liveRecordsByKey }
        if cachedOnly || !live.isEmpty { return CodexModelSpecifier.inputModalities(for: raw, recordsByKey: live) }
        let records = dependencies.load()
        guard let base = CodexModelSpecifier(raw: raw, catalogRecords: { records }).baseModel else { return nil }
        let key = CodexModelIdentity.key(base)
        return records.first { CodexModelIdentity.key($0.id) == key }?.inputModalities
    }

    package func resolvedOptions(
        staticOptions: [AgentModelOption],
        preferredLiveModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> [AgentModelOption] {
        // Resolve one catalog snapshot for the whole projection. Nested parsing,
        // labels, sorting, and variant generation must not consult persistence
        // again or mix this window's catalog with a different persisted catalog.
        let locale = dependencies.currentLocale()
        let live = liveRecords(preferred: preferredLiveModels, locale: locale)
        let records = live.isEmpty ? dependencies.load() : live
        let cached = lock.withLock { cachedOptions.first { $0.records == records && $0.locale == locale } }
        if let cached, cached.staticOptions == staticOptions { return cached.resolved }

        // A change to static defaults needs a fresh merge, but no new dynamic mapping.
        // Keep dependency callbacks outside the lock, including on concurrent misses.
        let dynamic = cached?.dynamicOptions ?? (records.isEmpty ? [] : dependencies.storedOptions(records))
        let result = dependencies.resolveOptions(dynamic, staticOptions, records)
        let entry = OptionsCacheEntry(
            records: records, locale: locale, dynamicOptions: dynamic, staticOptions: staticOptions, resolved: result
        )
        lock.withLock {
            if let index = cachedOptions.firstIndex(where: { $0.records == records }) {
                cachedOptions[index] = entry
            } else {
                cachedOptions.insert(entry, at: 0)
                if cachedOptions.count > 3 { cachedOptions.removeLast() }
            }
        }
        return result
    }

    private func remoteModels(
        from records: [CodexDynamicModelRecord]
    ) -> [CodexAppServerClient.RemoteModel] {
        records.map { record in
            CodexAppServerClient.RemoteModel(
                id: record.id,
                model: record.model,
                displayName: record.displayName,
                description: record.description,
                isDefault: record.isDefault,
                supportedReasoningEfforts: record.supportedReasoningEfforts.map {
                    CodexAppServerClient.RemoteReasoningEffort(
                        reasoningEffort: $0.reasoningEffort,
                        description: $0.description
                    )
                },
                defaultReasoningEffort: record.defaultReasoningEffort,
                inputModalities: record.inputModalities,
                serviceTiers: record.serviceTiers
            )
        }
    }
}
