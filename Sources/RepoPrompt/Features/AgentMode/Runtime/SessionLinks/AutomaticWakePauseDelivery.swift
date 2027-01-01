import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// One pending settings edge per runtime. Even a pause immediately followed by Resume must
/// retire old deadlines before automatic admission can reopen on the session actor.
struct AutomaticWakePauseDelivery {
    enum Work: Equatable { case pause, resume, pauseThenResume }
    private let pending = OSAllocatedUnfairLock<Work?>(initialState: nil)

    var blocksAdmission: Bool {
        pending.withLock { $0 != nil }
    }

    func enqueue(paused: Bool) -> Bool {
        pending.withLock { work in
            let needsHop = work == nil
            if paused {
                work = .pause
            } else if needsHop {
                work = .resume
            } else if work == .pause {
                work = .pauseThenResume
            }
            return needsHop
        }
    }

    func take() -> Work? {
        pending.withLock { work in
            defer { work = nil }
            return work
        }
    }

    func observe(_ runtime: AgentSessionLinkExecutionRuntime) -> AnyCancellable {
        GlobalSettingsStore.addSharedAutomaticWakePauseObserver { [weak runtime] paused in
            guard enqueue(paused: paused) else { return }
            Task { @AgentSessionActor [weak runtime] in
                guard let runtime, let work = take() else { return }
                if work != .resume {
                    runtime.agentSessionLinkAutomaticWakePauseDidChange(true)
                }
                if work != .pause {
                    runtime.agentSessionLinkAutomaticWakePauseDidChange(false)
                }
            }
        }
    }

    @AgentSessionActor
    func reconcile(_ runtime: AgentSessionLinkExecutionRuntime, paused: Bool) {
        if paused {
            for session in runtime.sessions.values {
                suspend(session, in: runtime)
            }
            return
        }
        guard !runtime.automaticWakeAdmissionPaused, runtime.commands.isAvailable(), runtime.scope?.isRetiring == false else { return }
        for session in runtime.sessions.values {
            guard let sessionID = session.activeAgentSessionID,
                  session.oversight.periodicIdleWakeEnabled || session.wantsOracleWake()
                  || !session.oversight.autoWakeSnoozes.isEmpty
                  || runtime.agentSessionLinkPassiveNoticesBySessionID[sessionID] != nil,
                  let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID)
            else { continue }
            if let snapshot = runtime.agentSessionLinkCurrentPassiveSnapshot(for: endpoint) {
                runtime.agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
            } else if !session.oversight.autoWakeSnoozes.isEmpty {
                runtime.agentSessionLinkReconcileAutoWakeSnoozes(endpoint: endpoint, session: session, currentReferences: nil)
            }
            if session.oversight.periodicIdleWakeEnabled || session.wantsOracleWake() {
                runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
            }
        }
    }

    @AgentSessionActor
    private func suspend(_ session: AgentTabSession, in runtime: AgentSessionLinkExecutionRuntime) {
        if let attempt = session.oversight.pendingAutoWake, !attempt.isManual {
            // Resume evaluates the retained snapshot once. Don't replay a parked timer's debt too.
            if attempt.isPeriodic, !session.oversight.pendingAutoWakeOwnsTransportBoundary {
                session.oversight.autoWakeReevaluationOwed = false
            }
            runtime.cancelAgentSessionLinkAutoWake(for: attempt.observerEndpoint, reason: .settingDisabled)
        }
        if session.oversight.pendingAutoWake?.isPeriodic == true {
            // A captured ACP producer still needs its settlement observation.
            session.oversight.invalidatePeriodicIdleSpan()
        } else if session.oversight.periodicEndpoint != nil {
            session.oversight.retirePeriodicScheduling()
        }
        if let task = session.oversight.snoozeDeadlineTask {
            task.cancel()
            session.oversight.snoozeDeadlineTask = nil
            session.oversight.snoozeTaskToken = nil
        }
    }
}
