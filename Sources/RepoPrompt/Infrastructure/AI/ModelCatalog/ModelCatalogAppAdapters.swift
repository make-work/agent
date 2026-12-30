import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Keeps an app-lifetime poller in step with its provider's switch.
/// Preserve Off edges even when On follows before the poller has drained its previous refresh.
@MainActor
func followProviderSwitch(
    _ feature: OptionalFeature,
    in settings: GlobalSettingsStore,
    suspend: () async -> Void,
    resume: () async -> Void
) async {
    let (changes, continuation) = AsyncStream<Bool>.makeStream()
    let subscription = settings.optionalFeatureChanges
        .map { $0.isOn(feature) }
        .prepend(settings.optionalFeatures().isOn(feature))
        .removeDuplicates()
        .sink { continuation.yield($0) }
    defer { subscription.cancel() }
    for await enabled in changes {
        if enabled, settings.optionalFeatures().isOn(feature) {
            await resume()
        } else {
            await suspend()
        }
    }
}

extension DevinModelCatalog {
    static var current: DevinModelCatalog {
        AgentModelCatalogRuntime.shared.acpRegistry.currentDevinCatalog()
    }
}

extension AgentACPModelRegistry.Dependencies {
    /// Construct operations without touching the store or advertised catalog until invoked.
    static func app(invalidate: @escaping (AgentProviderKind) -> Void) -> Self {
        Self(
            loadAll: { ACPDynamicModelStore.loadAll() },
            load: { ACPDynamicModelStore.load(providerID: $0) },
            save: { ACPDynamicModelStore.save($0, for: $1) },
            remove: { ACPDynamicModelStore.remove(providerID: $0) },
            invalidate: invalidate
        )
    }
}

extension CursorACPModelPollingService.Registry {
    static var app: Self {
        Self(
            update: { AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels($0, for: .cursor) },
            snapshot: { AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .cursor) },
            snapshotAfterWarm: { await AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshotAfterWarmingStandardStore(for: .cursor) }
        )
    }
}

extension CursorACPModelPollingService {
    static let shared: CursorACPModelPollingService = {
        let service = CursorACPModelPollingService(
            client: CursorACPControllerModelDiscoveryClient(),
            registry: .app,
            isSuspended: !GlobalSettingsStore.sharedOptionalFeatures().isOn(.cursor)
        )
        Task {
            await followProviderSwitch(
                .cursor, in: .shared, suspend: { await service.suspend() }, resume: { await service.resume() }
            )
        }
        return service
    }()
}

extension GrokBuildACPModelPollingService {
    static let shared: GrokBuildACPModelPollingService = {
        let service = GrokBuildACPModelPollingService(
            client: GrokBuildACPControllerModelDiscoveryClient(),
            registry: AgentModelCatalogRuntime.shared.acpRegistry,
            logFailure: { message in
                if AgentRuntimeProviderService.enableDebugLogging {
                    print("[GrokBuildACPModelPolling] refresh failed: \(message)")
                }
            },
            isSuspended: !GlobalSettingsStore.sharedOptionalFeatures().isOn(.grokBuild)
        )
        Task {
            await followProviderSwitch(
                .grokBuild, in: .shared, suspend: { await service.suspend() }, resume: { await service.resume() }
            )
        }
        return service
    }()
}

extension OpenCodeACPModelPollingService.Registry {
    static var app: Self {
        Self(
            update: { AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels($0, for: .openCode) },
            snapshot: { AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .openCode) },
            snapshotAfterWarm: { await AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshotAfterWarmingStandardStore(for: .openCode) }
        )
    }
}

extension OpenCodeACPModelPollingService {
    static let shared: OpenCodeACPModelPollingService = {
        let service = OpenCodeACPModelPollingService(
            client: OpenCodeACPControllerModelDiscoveryClient(),
            registry: .app,
            isSuspended: !GlobalSettingsStore.sharedOptionalFeatures().isOn(.openCode)
        )
        Task {
            await followProviderSwitch(
                .openCode, in: .shared, suspend: { await service.suspend() }, resume: { await service.resume() }
            )
        }
        return service
    }()
}

/// App convenience boundaries retain the existing lazy persisted-catalog lookup.
/// The interpretation owners accept that lookup explicitly and never read app storage.
extension CodexModelSpecifier {
    init(raw: String?, discoveredRecords: @autoclosure () -> [CodexDynamicModelRecord] = CodexDynamicModelStore.load()) {
        self.init(raw: raw, catalogRecords: discoveredRecords)
    }

    static func splitLegacyModelID(
        _ raw: String?,
        discoveredRecords: @autoclosure () -> [CodexDynamicModelRecord] = CodexDynamicModelStore.load()
    ) -> (baseModel: String?, reasoningEffort: ReasoningEffort?, serviceTier: String?) {
        splitLegacyModelID(raw, catalogRecords: discoveredRecords)
    }
}

extension CodexServiceTierVariantCatalog {
    static func isFastVariant(rawModel: String?) -> Bool {
        isFastVariant(rawModel: rawModel, catalogRecords: { CodexDynamicModelStore.load() })
    }

    static func serviceTierAwareBaseID(for rawModel: String) -> String {
        serviceTierAwareBaseID(for: rawModel, catalogRecords: { CodexDynamicModelStore.load() })
    }

    static func fastVariantID(
        baseModelID: String,
        reasoningEffort: CodexReasoningEffort?,
        discoveredRecords: @autoclosure () -> [CodexDynamicModelRecord] = CodexDynamicModelStore.load()
    ) -> String? {
        fastVariantID(baseModelID: baseModelID, reasoningEffort: reasoningEffort, catalogRecords: discoveredRecords)
    }
}

extension CodexDynamicModelMapper {
    static func options(from remoteModels: [CodexAppServerClient.RemoteModel]) -> [CodexDynamicModelOption] {
        let records = remoteModels.map { model in
            CodexDynamicModelRecord(
                id: model.id,
                model: model.model,
                displayName: model.displayName,
                description: model.description,
                isDefault: model.isDefault,
                supportedReasoningEfforts: model.supportedReasoningEfforts.map {
                    CodexDynamicReasoningRecord(reasoningEffort: $0.reasoningEffort, description: $0.description)
                },
                defaultReasoningEffort: model.defaultReasoningEffort,
                inputModalities: model.inputModalities,
                serviceTiers: model.serviceTiers
            )
        }
        return options(from: records)
    }

    static func options(from records: [CodexDynamicModelRecord]) -> [CodexDynamicModelOption] {
        // The records being mapped are the catalog snapshot for the whole projection;
        // nested parsing and labels must not consult persistence again.
        options(from: records, catalogRecords: { records })
    }

    static func optionPrecedes(_ lhs: CodexDynamicModelOption, _ rhs: CodexDynamicModelOption) -> Bool {
        optionPrecedes(lhs, rhs, catalogRecords: { [] })
    }

    static func displayName(forModelID id: String, records: [CodexDynamicModelRecord]) -> String? {
        displayName(forModelID: id, records: records, catalogRecords: { records })
    }
}
