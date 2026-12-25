import Foundation
import RepoPromptAgentRuntime
import RepoPromptShared

@MainActor
enum OperatorPresenceRouting {
    private static func lookup(_ target: OperatorPresence.Target) -> WindowOperatorPresence? {
        if let id = target.sessionID { return WindowOperatorPresence.displayed(sessionID: id) }
        if let id = target.windowID { return WindowOperatorPresence.lookup(windowID: id) }
        return nil
    }

    /// Lock-backed presence value readable from any thread without hopping to the main actor.
    nonisolated static func presenceState(
        for sessionID: UUID,
        tabID: UUID? = nil,
        at now: ContinuousClock.Instant = .now
    ) -> OperatorPresenceState? {
        OperatorPresenceCoordinator.sharedPresenceState(for: sessionID, tabID: tabID, at: now)
    }

    /// Lock-backed listed window presence readable from any thread without hopping to the main actor.
    nonisolated static func listedState(
        windowID: Int,
        workspaceID: UUID?,
        tabID: UUID?,
        at now: ContinuousClock.Instant = .now
    ) -> String? {
        OperatorPresenceCoordinator.sharedListedState(
            windowID: windowID, workspaceID: workspaceID, tabID: tabID, at: now
        )
    }

    nonisolated static func handleAdmitted(_ params: OperatorPresence.SocketParameters) async -> OperatorPresence.Response {
        // Bound the copy while retaining the overflow byte for decodeDocument's size check.
        let data = Data(params.document.utf8.prefix(OperatorPresence.maximumRequestBytes + 1))
        guard let request = try? OperatorPresence.Request.decodeDocument(data) else {
            return .init(requestID: nil, error: "invalid_request")
        }
        guard !Task.isCancelled else {
            return .init(requestID: request.requestID, error: "unavailable")
        }
        return await request.isExtended ? applyExtended(request) : apply(request)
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

    /// Reaches any live chat that shares presence, shown or not. It answers once states and
    /// reservations are settled, without waiting for an agent to start.
    private static func applyExtended(_ request: OperatorPresence.Request) async -> OperatorPresence.Response {
        let index = WindowStatesManager.shared.operatorPresenceIndex
        guard !Task.isCancelled else { return .init(requestID: request.requestID, error: "unavailable") }
        let state: OperatorPresenceState = request.action == .away || request.action == .announceAway ? .away : .here
        let sessions = request.targets.map { target in
            target.sessionID ?? target.windowID.flatMap { WindowOperatorPresence.attached(windowID: $0)?.target?.sessionID }
        }
        let outcome = await index.perform(
            state, announces: request.action == .announce || request.action == .announceAway,
            presents: request.bringToFront == true, on: request.isGlobal ? nil : Set(sessions.compactMap(\.self))
        ).value
        if request.isGlobal {
            let item = outcome.wakes.isEmpty ? OperatorPresence.Item(index: 0, error: "unavailable") : .init(
                index: 0, state: state.rawValue, counts: .init(wakes: Array(outcome.wakes.values)),
                fronted: request.bringToFront == true ? !outcome.fronted.isEmpty : nil
            )
            return .init(requestID: request.requestID, results: [item])
        }
        var seen = Set<UUID>()
        return .init(requestID: request.requestID, results: sessions.enumerated().map { position, session in
            guard let session, let wake = outcome.wakes[session] else { return .init(index: position, error: "unavailable") }
            guard seen.insert(session).inserted else { return .init(index: position, error: "ambiguous") }
            return .init(
                index: position, state: state.rawValue, counts: .init(wakes: [wake]),
                fronted: request.bringToFront == true ? outcome.fronted.contains(session) : nil
            )
        })
    }
}
