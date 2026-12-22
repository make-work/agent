import Foundation
import RepoPromptShared

@MainActor
enum OperatorPresenceRouting {
    private static func lookup(_ target: OperatorPresence.Target) -> WindowOperatorPresence? {
        if let id = target.sessionID { return WindowOperatorPresence.displayed(sessionID: id) }
        if let id = target.windowID { return WindowOperatorPresence.lookup(windowID: id) }
        return nil
    }

    nonisolated static func handleAdmitted(_ params: OperatorPresence.SocketParameters) async -> OperatorPresence.Response {
        // Bound the copy while retaining the overflow byte for decodeDocument's size check.
        let data = Data(params.document.utf8.prefix(OperatorPresence.maximumRequestBytes + 1))
        guard let request = try? OperatorPresence.Request.decodeDocument(data) else {
            return .init(requestID: nil, error: "invalid_request")
        }
        return await apply(request)
    }

    private static func apply(_ request: OperatorPresence.Request) async -> OperatorPresence.Response {
        // Freeze the displayed targets before any announce suspends. Never follow a window to another session.
        let snapshots = request.targets.map { target in lookup(target).map { ($0, $0.generation, $0.target) } }
        var seen = Set<ObjectIdentifier>()
        var results: [OperatorPresence.Item] = []
        for (index, target) in request.targets.enumerated() {
            guard let (presence, generation, displayed) = snapshots[index] else {
                let error = WindowOperatorPresence.failure(sessionID: target.sessionID, windowID: target.windowID)
                let known = ["not_displayed", "ambiguous", "minimized", "stale"]
                results.append(.init(index: index, error: known.contains(error) ? error : "unavailable"))
                continue
            }
            guard seen.insert(ObjectIdentifier(presence)).inserted else {
                results.append(.init(index: index, error: "ambiguous"))
                continue
            }
            guard !Task.isCancelled, lookup(target) === presence, presence.generation == generation else {
                results.append(.init(index: index, error: "stale"))
                continue
            }
            guard presence.participates else {
                results.append(.init(index: index, error: "unavailable"))
                continue
            }
            let wake: String
            if request.action == .announce {
                let result = await presence.announce()
                wake = result == "unconfirmed" ? "unavailable" : result
            } else {
                presence.setHere(request.action == .here)
                wake = "none"
            }
            if lookup(target) !== presence || presence.target != displayed || wake == "stale" {
                results.append(.init(index: index, error: "stale"))
            } else {
                results.append(.init(index: index, state: presence.state, wake: wake))
            }
        }
        return .init(requestID: request.requestID, results: results)
    }
}
