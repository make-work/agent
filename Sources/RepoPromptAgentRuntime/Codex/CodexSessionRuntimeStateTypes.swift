import Foundation
import os

package struct CodexComputerUseActivation: Equatable {
    private static let switchOffCounter = OSAllocatedUnfairLock(initialState: 0)
    package static var switchOffCount: Int {
        switchOffCounter.withLock { $0 }
    }

    package static func recordSwitchOff() {
        switchOffCounter.withLock { $0 += 1 }
    }

    // An activation can predate the controller that will serve the next message.
    private let armedAt = Self.switchOffCount
    package var stayedOn: Bool {
        armedAt == Self.switchOffCount
    }

    package let id: UUID
    package let createdAt: Date

    package init(id: UUID, createdAt: Date) {
        self.id = id
        self.createdAt = createdAt
    }
}

package struct AgentCodexWatchdogState: Equatable {
    package var lastProgressAt: Date?
    package var progressGeneration: UInt64
    package var suppressUntil: Date?
    /// Bounded, in-memory identity for the last ambiguous upstream probe.
    /// Never logged or persisted; real provider/tool progress clears it.
    package var lastAmbiguousProbeKind: String?
    package var lastAmbiguousProbeFingerprint: String?
    package var ambiguousActiveProbeCount: Int
    /// Extra time granted to an unchanged active turn before the watchdog may reattach.
    /// Read only by the active-turn probe decision; real Codex progress clears it.
    package var activeTurnGrace: ActiveTurnGrace?
    /// Progress generation that already used the one-time "still in progress" extension.
    package var stillInProgressGraceGeneration: UInt64?
    /// Watchdog-owned status pill text, cleared with the grace when Codex progresses.
    package var ownedStatusText: String?
    /// Turn that already received the capacity transcript notice; survives watchdog resets.
    package var capacityNoticeTurnKey: String?

    package struct ActiveTurnGrace: Equatable {
        package enum Reason: Equatable {
            case stillInProgress
            case capacityRetry
        }

        package var until: Date
        package var reason: Reason

        package init(until: Date, reason: Reason) {
            self.until = until
            self.reason = reason
        }
    }

    package init(
        lastProgressAt: Date? = nil,
        progressGeneration: UInt64 = 0,
        suppressUntil: Date? = nil,
        lastAmbiguousProbeKind: String? = nil,
        lastAmbiguousProbeFingerprint: String? = nil,
        ambiguousActiveProbeCount: Int = 0,
        activeTurnGrace: ActiveTurnGrace? = nil,
        stillInProgressGraceGeneration: UInt64? = nil,
        ownedStatusText: String? = nil,
        capacityNoticeTurnKey: String? = nil
    ) {
        self.lastProgressAt = lastProgressAt
        self.progressGeneration = progressGeneration
        self.suppressUntil = suppressUntil
        self.lastAmbiguousProbeKind = lastAmbiguousProbeKind
        self.lastAmbiguousProbeFingerprint = lastAmbiguousProbeFingerprint
        self.ambiguousActiveProbeCount = ambiguousActiveProbeCount
        self.activeTurnGrace = activeTurnGrace
        self.stillInProgressGraceGeneration = stillInProgressGraceGeneration
        self.ownedStatusText = ownedStatusText
        self.capacityNoticeTurnKey = capacityNoticeTurnKey
    }
}

package enum AgentCodexNativeStartupDisposition: Equatable {
    case fresh
    case resumed
    case resumeFellBackToFresh
    case resumeTimedOut
}

/// Exact provider reference known to exceed the resume frame budget in this session.
package struct AgentCodexOversizedResumeTarget: Equatable {
    package var conversationID: String?
    package var rolloutPath: String?

    package init(conversationID: String? = nil, rolloutPath: String? = nil) {
        self.conversationID = conversationID
        self.rolloutPath = rolloutPath
    }
}

package struct AgentCodexResumeTimeoutState: Equatable {
    package var conversationID: String?
    package var rolloutPath: String?
    package var consecutiveTimeouts: Int

    package init(conversationID: String? = nil, rolloutPath: String? = nil, consecutiveTimeouts: Int = 0) {
        self.conversationID = conversationID
        self.rolloutPath = rolloutPath
        self.consecutiveTimeouts = consecutiveTimeouts
    }
}

package struct AgentCodexNativeToolLivenessState: Equatable {
    package struct Key: Hashable {
        package let invocationID: UUID?
        package let fallbackSignature: String

        package init(invocationID: UUID?, fallbackSignature: String) {
            self.invocationID = invocationID
            self.fallbackSignature = fallbackSignature
        }
    }

    package struct Execution: Equatable {
        package let toolName: String
        package let turnID: String?
        package let startedAt: Date
        package var lastSignalAt: Date
        package var processID: String?
        package var sawRunningUpdate: Bool
        package var boundedWait: BoundedWait?

        package struct BoundedWait: Equatable {
            package let until: Date
            package let attempt: UUID
            package let stopGeneration: UUID

            /// Only explicit wait primitives up to one hour. Never treat a general RPC timeout as a wait.
            package init?(tool: String, arguments: String?, startedAt: Date, attempt: UUID, stopGeneration: UUID) {
                guard let arguments, arguments.utf8.count <= 4096 else { return nil }
                struct Input: Decodable {
                    let command: String?
                    let argv: [String]?
                    let timeout_ms: Int?
                }
                guard let input = try? JSONDecoder().decode(Input.self, from: Data(arguments.utf8)) else { return nil }
                let duration: TimeInterval
                if tool == "wait_agent", let ms = input.timeout_ms {
                    duration = Double(ms) / 1000
                } else if tool == "bash" {
                    // Native commandExecution and exec_command_begin. Do not interpret shell syntax.
                    let command: String
                    switch (input.command, input.argv) {
                    case let (text?, nil): command = text
                    case let (nil, argv?) where argv.count == 2 && argv[0] == "sleep": command = "sleep " + argv[1]
                    case let (nil, argv?) where argv.count == 3 && ["/bin/zsh", "/bin/bash", "/bin/sh"].contains(argv[0]) && ["-lc", "-c"].contains(argv[1]): command = argv[2]
                    default: return nil
                    }
                    guard let match = command.wholeMatch(of: #/sleep ([0-9]{1,4})/#), let seconds = Int(match.1) else { return nil }
                    duration = Double(seconds)
                } else {
                    return nil
                }
                guard duration > 0, duration <= 3600 else { return nil }
                until = startedAt.addingTimeInterval(duration)
                self.attempt = attempt
                self.stopGeneration = stopGeneration
            }
        }

        package init(
            toolName: String,
            turnID: String?,
            startedAt: Date,
            lastSignalAt: Date,
            processID: String? = nil,
            sawRunningUpdate: Bool = false
        ) {
            self.toolName = toolName
            self.turnID = turnID
            self.startedAt = startedAt
            self.lastSignalAt = lastSignalAt
            self.processID = processID
            self.sawRunningUpdate = sawRunningUpdate
        }
    }

    package var inFlight: [Key: Execution]

    package init(inFlight: [Key: Execution] = [:]) {
        self.inFlight = inFlight
    }
}
