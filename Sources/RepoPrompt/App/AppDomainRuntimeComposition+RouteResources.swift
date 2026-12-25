import Foundation
import RepoPromptDomainRuntime

extension AppDomainRuntimeComposition {
    struct WeakRouteResources: @unchecked Sendable {
        weak var owner: MCPHostRouteResources?
    }

    enum IndependentRouteLookup {
        case unregistered
        case unavailable
        case available(MCPHostRouteResources)
    }

    func recordRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) {
        guard owner.identity.kind == .independent, let descriptor = owner.descriptor else { return }
        let key = ObjectIdentifier(runtime)
        independentRouteOwners.withLock { owners in
            let existing = owners[key]?[descriptor.windowID]?.owner
            if let generation = existing?.descriptor?.generation, generation > descriptor.generation { return }
            if let existing, existing !== owner { existing.runRouteBindings.withdrawStartupCatalog() }
            owners[key, default: [:]][descriptor.windowID] = .init(owner: owner)
        }
    }

    func forgetRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) {
        let key = ObjectIdentifier(runtime)
        independentRouteOwners.withLock { owners in
            guard owners[key]?[owner.identity.routeID]?.owner === owner else { return }
            owner.runRouteBindings.withdrawStartupCatalog()
            owners[key]?.removeValue(forKey: owner.identity.routeID)
            if owners[key]?.isEmpty == true { owners.removeValue(forKey: key) }
        }
    }

    /// The synchronous owner fence used when checking a previously registered provider route.
    func hasRecordedRouteResources(_ owner: MCPHostRouteResources, in runtime: MCPDomainRuntime) -> Bool {
        recordedOwner(routeID: owner.identity.routeID, key: ObjectIdentifier(runtime)) === owner
    }

    private func recordedOwner(routeID: Int, key: ObjectIdentifier) -> MCPHostRouteResources? {
        independentRouteOwners.withLock { $0[key]?[routeID]?.owner }
    }

    func liveIndependentRouteOwners() async -> [MCPHostRouteResources] {
        let runtime = runtime
        let key = ObjectIdentifier(runtime)
        let routeIDs = independentRouteOwners.withLock { owners -> [Int] in
            let live = owners[key]?.filter { $0.value.owner != nil } ?? [:]
            owners[key] = live.isEmpty ? nil : live
            return Array(live.keys)
        }
        guard !routeIDs.isEmpty else { return [] }
        let descriptors = await runtime.routingCoordinator.windowDescriptors(for: routeIDs)
        return descriptors.compactMap { descriptor in
            guard !descriptor.isClosing, let owner = recordedOwner(routeID: descriptor.windowID, key: key),
                  !owner.isClosing, owner.descriptor?.generation == descriptor.generation else { return nil }
            return owner
        }
    }

    /// Resolve only an independently registered route. No window, writer, catalog or admission
    /// is manufactured by this index, and a stale owner cannot win against the domain generation.
    func independentRouteResources(
        routeID: Int,
        in suppliedRuntime: MCPDomainRuntime? = nil
    ) async -> IndependentRouteLookup {
        let runtime = suppliedRuntime ?? runtime
        let key = ObjectIdentifier(runtime)
        let registered = independentRouteOwners.withLock { owners -> Bool? in
            guard let entry = owners[key]?[routeID] else { return nil }
            guard entry.owner == nil else { return true }
            owners[key]?.removeValue(forKey: routeID)
            if owners[key]?.isEmpty == true { owners.removeValue(forKey: key) }
            return false
        }
        guard let registered else { return .unregistered }
        guard registered else { return .unavailable }
        let currentDescriptor = await runtime.routingCoordinator.windowDescriptor(windowID: routeID)
        guard let owner = recordedOwner(routeID: routeID, key: key),
              !owner.isClosing,
              let descriptor = owner.descriptor,
              let currentDescriptor, currentDescriptor.generation == descriptor.generation, !currentDescriptor.isClosing
        else { return .unavailable }
        return .available(owner)
    }
}
