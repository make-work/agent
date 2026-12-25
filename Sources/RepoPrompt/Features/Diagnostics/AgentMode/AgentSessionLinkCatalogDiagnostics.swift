import CryptoKit
import Foundation
import OSLog
import RepoPromptInstrumentation

/// Low-volume, always-on local diagnostics for oversight catalog convergence.
/// Accepts only closed enums, booleans, generations, revisions, and hashed identifiers.
enum AgentSessionLinkCatalogDiagnostics {
    enum Presence: String, Equatable {
        case present
        case absent
        case unknown

        init(_ value: Bool?) {
            switch value {
            case true: self = .present
            case false: self = .absent
            case nil: self = .unknown
            }
        }
    }

    enum Event: String, Equatable {
        case catalogPublished = "catalog-published"
        case projectionEvaluated = "projection-evaluated"
        case repairTransition = "repair-transition"
        case toolCallReceived = "tool-call-received"
    }

    typealias Outcome = AgentSessionLinkCatalogOutcome

    struct Record: Equatable {
        let event: Event
        let outcome: Outcome?
        let run: String
        let tab: String
        let connection: String
        let revision: UInt64?
        let routingGeneration: UInt64?
        let lifecycleGeneration: UInt64?
        let routePresent: Bool?
        let catalog: Presence?
        let outbound: Presence?

        var renderedLine: String {
            let outcomeValue = outcome?.rawValue ?? "nil"
            let revisionValue = revision.map(String.init) ?? "nil"
            let routingGenerationValue = routingGeneration.map(String.init) ?? "nil"
            let lifecycleGenerationValue = lifecycleGeneration.map(String.init) ?? "nil"
            let routePresentValue = routePresent.map(String.init) ?? "nil"
            let catalogValue = catalog?.rawValue ?? "nil"
            let outboundValue = outbound?.rawValue ?? "nil"
            return [
                "event=\(event.rawValue)",
                "outcome=\(outcomeValue)",
                "run=\(run)",
                "tab=\(tab)",
                "connection=\(connection)",
                "revision=\(revisionValue)",
                "routingGeneration=\(routingGenerationValue)",
                "lifecycleGeneration=\(lifecycleGenerationValue)",
                "routePresent=\(routePresentValue)",
                "catalog=\(catalogValue)",
                "outbound=\(outboundValue)"
            ].joined(separator: " ")
        }
    }

    // Logger.isEnabled(type:) lacks SDK availability annotations but is absent
    // from older supported macOS runtimes. Query the underlying OSLog instead.
    private static let logHandle = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt",
        category: "AgentSessionLinkCatalog"
    )
    private static let logger = Logger(logHandle)

    typealias LaneCreationAddFailureBranch = WorkspaceRestoreLaneAddFailureBranch

    static func laneCreationAddFailed(
        branch: LaneCreationAddFailureBranch,
        reason: String? = nil
    ) {
        logger.notice("event=create-lane-add-failed branch=\(branch.rawValue, privacy: .public) reason=\(reason ?? "none", privacy: .public)")
    }

    #if DEBUG
        private final class TestCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var isCapturing = false
            private var records: [Record] = []

            func begin() {
                lock.lock()
                records.removeAll(keepingCapacity: true)
                isCapturing = true
                lock.unlock()
            }

            func append(_ record: Record) {
                lock.lock()
                if isCapturing {
                    records.append(record)
                }
                lock.unlock()
            }

            func end() -> [Record] {
                lock.lock()
                defer { lock.unlock() }
                isCapturing = false
                return records
            }
        }

        private static let testCapture = TestCapture()

        static func beginCaptureForTesting() {
            testCapture.begin()
        }

        static func endCaptureForTesting() -> [Record] {
            testCapture.end()
        }
    #endif

    static func catalogPublished(
        runID: UUID,
        tabID: UUID?,
        connectionID: UUID?,
        revision: UInt64,
        routingGeneration: UInt64?,
        lifecycleGeneration: UInt64?,
        routePresent: Bool,
        catalog: Bool?,
        outbound: Bool?
    ) {
        emit(Record(
            event: .catalogPublished,
            outcome: nil,
            run: hashedID(runID),
            tab: hashedID(tabID),
            connection: hashedID(connectionID),
            revision: revision,
            routingGeneration: routingGeneration,
            lifecycleGeneration: lifecycleGeneration,
            routePresent: routePresent,
            catalog: Presence(catalog),
            outbound: Presence(outbound)
        ))
    }

    static func projectionEvaluated(
        runID: UUID,
        tabID: UUID,
        revision: UInt64,
        catalog: Bool?,
        outbound: Bool?,
        outcome: Outcome
    ) {
        emit(Record(
            event: .projectionEvaluated,
            outcome: outcome,
            run: hashedID(runID),
            tab: hashedID(tabID),
            connection: "nil",
            revision: revision,
            routingGeneration: nil,
            lifecycleGeneration: nil,
            routePresent: nil,
            catalog: Presence(catalog),
            outbound: Presence(outbound)
        ))
    }

    static func repairTransition(runID: UUID?, tabID: UUID, outcome: Outcome) {
        emit(Record(
            event: .repairTransition,
            outcome: outcome,
            run: hashedID(runID),
            tab: hashedID(tabID),
            connection: "nil",
            revision: nil,
            routingGeneration: nil,
            lifecycleGeneration: nil,
            routePresent: nil,
            catalog: nil,
            outbound: nil
        ))
    }

    /// One bounded record at an attempt's final qualification; never input to the decision.
    @discardableResult
    static func quietQualification(
        periodic: Bool, outcome: AgentSessionLinkQuietReleaseOutcome
    ) -> Bool {
        guard logHandle.isEnabled(type: .default) else { return false }
        logger.notice("event=quiet-qualification periodic=\(periodic, privacy: .public) outcome=\(outcome.rawValue, privacy: .public)")
        return true
    }

    /// The first route check still failing when a send's bounded route wait ran out.
    enum RouteGap: String {
        case policy
        case notConnected = "not-connected"
        case connectionState = "connection-state"
        case attemptMismatch = "attempt-mismatch"
        case endpoint
        /// Every check passes now, so the state changed after the wait ended.
        case changed
    }

    /// One line per route wait that ran out; never input to the decision. Returns the logged line.
    @discardableResult
    static func routeUnavailable(
        _ gap: RouteGap, isSteering: Bool, runID: UUID, tabID: UUID, waited: Duration
    ) -> String {
        let line = [
            "event=route-unavailable",
            "reason=\(gap.rawValue)",
            "input=\(isSteering ? "steering" : "first-send")",
            "run=\(hashedID(runID))",
            "tab=\(hashedID(tabID))",
            "waitedMs=\(Int(waited / .milliseconds(1)))"
        ].joined(separator: " ")
        logger.notice("\(line, privacy: .public)")
        return line
    }

    /// One line per run that ended before its first turn without a user Stop. Returns the logged line.
    @discardableResult
    static func runStartEnded(
        _ reason: AgentRunStartEndReason, sessionID: UUID, runID: UUID?, elapsed: Duration
    ) -> String {
        let line = [
            "event=run-start-ended",
            "reason=\(reason.rawValue)",
            "session=\(hashedID(sessionID))",
            "run=\(hashedID(runID))",
            "elapsedMs=\(Int(elapsed / .milliseconds(1)))"
        ].joined(separator: " ")
        logger.notice("\(line, privacy: .public)")
        return line
    }

    static func toolCallReceived(runID: UUID?, tabID: UUID?, connectionID: UUID) {
        emit(Record(
            event: .toolCallReceived,
            outcome: nil,
            run: hashedID(runID),
            tab: hashedID(tabID),
            connection: hashedID(connectionID),
            revision: nil,
            routingGeneration: nil,
            lifecycleGeneration: nil,
            routePresent: nil,
            catalog: nil,
            outbound: nil
        ))
    }

    private static func emit(_ record: Record) {
        logger.notice("\(record.renderedLine, privacy: .public)")
        #if DEBUG
            testCapture.append(record)
        #endif
    }

    private static func hashedID(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        let digest = SHA256.hash(data: Data(id.uuidString.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

/// App-owned synchronous implementation; the extracted contract never sees unhashed output.
struct AppAgentSessionLinkCatalogEventSink: AgentSessionLinkCatalogEventSink {
    func record(_ event: AgentSessionLinkCatalogEvent) {
        switch event {
        case let .catalogPublished(runID, tabID, connectionID, revision, routingGeneration, lifecycleGeneration, routePresent, catalog, outbound):
            AgentSessionLinkCatalogDiagnostics.catalogPublished(
                runID: runID,
                tabID: tabID,
                connectionID: connectionID,
                revision: revision,
                routingGeneration: routingGeneration,
                lifecycleGeneration: lifecycleGeneration,
                routePresent: routePresent,
                catalog: catalog,
                outbound: outbound
            )
        case let .projectionEvaluated(runID, tabID, revision, catalog, outbound, outcome):
            AgentSessionLinkCatalogDiagnostics.projectionEvaluated(
                runID: runID,
                tabID: tabID,
                revision: revision,
                catalog: catalog,
                outbound: outbound,
                outcome: outcome
            )
        case let .repairTransition(runID, tabID, outcome):
            AgentSessionLinkCatalogDiagnostics.repairTransition(runID: runID, tabID: tabID, outcome: outcome)
        case let .toolCallReceived(runID, tabID, connectionID):
            AgentSessionLinkCatalogDiagnostics.toolCallReceived(runID: runID, tabID: tabID, connectionID: connectionID)
        case let .quietQualification(periodic, outcome):
            AgentSessionLinkCatalogDiagnostics.quietQualification(periodic: periodic, outcome: outcome)
        }
    }
}
