import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Provider-only, process-local reservation/acceptance. No transcript row, disk read or wake.
@AgentSessionActor
package final class OracleBackgroundAwareness {
    private nonisolated static func text(finished: Int, running: Int) -> String {
        AgentSessionLinkPromptBudgets.oracleAwarenessText(finished: finished, running: running)
    }

    package nonisolated static let maximumTextScalars = AgentSessionLinkPromptBudgets.oracleAwarenessMaximumTextScalars

    package struct Context: Equatable {
        package let owner: OracleBackgroundInvocationRegistry.Owner
        package let runID: UUID
        package let providerID: ObjectIdentifier?
        package let generation: UUID

        package init(
            owner: OracleBackgroundInvocationRegistry.Owner,
            runID: UUID,
            providerID: ObjectIdentifier?,
            generation: UUID
        ) {
            self.owner = owner
            self.runID = runID
            self.providerID = providerID
            self.generation = generation
        }
    }

    package struct Reservation {
        package let id: UUID
        package let context: Context
        package let epoch: UUID?
        package let revision: UInt64
        package let finishedTurnIDs: Set<UUID>
        package let running: Int
        package let text: String
        package func decorating(_ base: String) -> String {
            base.isEmpty ? text : base + "\n\n" + text
        }

        package func decorating(_ base: AgentMessage) -> AgentMessage {
            var message = base
            message.userMessage = decorating(base.userMessage)
            return message
        }

        package init(
            id: UUID,
            context: Context,
            epoch: UUID?,
            revision: UInt64,
            finishedTurnIDs: Set<UUID>,
            running: Int,
            text: String
        ) {
            self.id = id
            self.context = context
            self.epoch = epoch
            self.revision = revision
            self.finishedTurnIDs = finishedTurnIDs
            self.running = running
            self.text = text
        }
    }

    private var contextGeneration = UUID()
    private var currentContext: Context?
    private var cachedEpoch: UUID?
    private var cachedRevision: UInt64?
    private var cachedText: String?
    private var cachedFinishedTurnIDs: Set<UUID> = []
    private var cachedRunning = 0
    private var acceptedRunning: Int?
    private var inFlight: Reservation?

    package func resetContext() {
        contextGeneration = UUID()
        currentContext = nil
        acceptedRunning = nil
        inFlight = nil
    }

    package func reserve(owner: OracleBackgroundInvocationRegistry.Owner, runID: UUID, providerID: ObjectIdentifier?, registry: OracleBackgroundInvocationRegistry) -> Reservation? {
        guard !registry.admissionIsClosed(for: owner) else { return nil }
        let context = Context(owner: owner, runID: runID, providerID: providerID, generation: contextGeneration)
        if currentContext != context {
            currentContext = context
            acceptedRunning = nil
            inFlight = nil
        }
        let version = registry.awarenessVersion(for: owner)
        if cachedRevision != version.generation || cachedEpoch != version.epoch {
            cachedEpoch = version.epoch
            cachedRevision = version.generation
            let finished = registry.owedTurnIDs(for: owner)
            let running = registry.liveInvocations(for: owner).count
            cachedFinishedTurnIDs = finished
            cachedRunning = running
            cachedText = finished.isEmpty && running == 0 ? nil : Self.text(finished: finished.count, running: running)
        }
        guard let text = cachedText, inFlight == nil,
              !cachedFinishedTurnIDs.isEmpty || cachedRunning != acceptedRunning else { return nil }
        let reservation = Reservation(
            id: UUID(), context: context, epoch: version.epoch, revision: version.generation,
            finishedTurnIDs: cachedFinishedTurnIDs, running: cachedRunning, text: text
        )
        inFlight = reservation
        return reservation
    }

    package func release(_ reservation: Reservation?) {
        guard let reservation, inFlight?.id == reservation.id else { return }
        inFlight = nil
    }

    package func accept(_ reservation: Reservation?, registry: OracleBackgroundInvocationRegistry? = nil) {
        guard let reservation, inFlight?.id == reservation.id, currentContext == reservation.context else { return }
        let registry = registry ?? OracleBackgroundInvocationRegistry.shared
        guard registry.awarenessVersion(for: reservation.context.owner).epoch == reservation.epoch else {
            inFlight = nil
            return
        }
        acceptedRunning = reservation.running
        registry.markTold(reservation.finishedTurnIDs, owner: reservation.context.owner)
        inFlight = nil
    }

    package init() {}
}
