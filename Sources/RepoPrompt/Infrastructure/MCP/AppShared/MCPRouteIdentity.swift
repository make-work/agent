import Foundation
import os

/// One non-reusing integer namespace for the existing transport wire format. A host route is
/// not a presentation window; allocating one must not change the latest physical window ID.
enum MCPRouteIdentityAllocator {
    private struct State: Sendable {
        var nextID = 0
        var latestWindowID = 0
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var latestWindowID: Int {
        state.withLock(\.latestWindowID)
    }

    static func allocateWindowID() -> Int {
        state.withLock { s in
            precondition(s.nextID < .max, "MCP route identity space exhausted")
            s.nextID += 1
            s.latestWindowID = s.nextID
            return s.nextID
        }
    }

    static func allocateHost() -> MCPHostRouteIdentity {
        let routeID = state.withLock { s in
            precondition(s.nextID < .max, "MCP route identity space exhausted")
            s.nextID += 1
            return s.nextID
        }
        return MCPHostRouteIdentity(id: UUID(), routeID: routeID, kind: .independent)
    }
}

/// The UUID identifies resource ownership; the integer is a compatible transport route key.
struct MCPHostRouteIdentity: Equatable {
    enum Kind: Equatable { case independent }

    let id: UUID
    let routeID: Int
    let kind: Kind

    static func independent(_ routeID: Int) -> Self {
        .init(id: UUID(), routeID: routeID, kind: .independent)
    }
}
