//
//  AgentOnboardingGate.swift
//  RepoPrompt
//
//  Created by RepoPrompt on 2026-02-05.
//

import Combine
import Foundation
import RepoPromptShared

// MARK: - Agent Onboarding Gate

/// CE keeps its tour preference. Agent's first-run authority is the admitted profile receipt.
@MainActor
enum AgentOnboardingGate {
    nonisolated static let hasSeenOnboardingKey = "agentOnboardingHasSeen"

    nonisolated static var usesAgentSetup: Bool {
        MCPFilesystemIdentity.current.product == .minibrainAgent
    }

    static var isSetupPending: Bool {
        #if DEBUG
            if let testSetupPending { return testSetupPending() }
            if testSetupWait != nil { return true }
        #endif
        return MinibrainProfileBootstrap.pendingSetupTransaction != nil
    }

    /// Window claims come and go. Only a durable acknowledgement releases automatic discovery.
    private static let setupFinished = PassthroughSubject<Void, Never>()

    #if DEBUG
        @TaskLocal static var testSetupPending: (@Sendable () -> Bool)?
        @TaskLocal static var testSetupWait: (@Sendable () async -> Void)?
    #endif

    /// Use the owner's existing task slot so replacement, deselection and close cancel the wait too.
    static func discoveryTask(_ discover: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task {
            await waitForSetupIfNeeded()
            guard !Task.isCancelled else { return }
            await discover()
        }
    }

    static func waitForSetupIfNeeded() async {
        #if DEBUG
            if let testSetupWait { return await testSetupWait() }
        #endif
        guard isSetupPending else { return }
        for await _ in setupFinished.values {
            return
        }
    }

    static func shouldShow() -> Bool {
        if usesAgentSetup { return isSetupPending }
        return !UserDefaults.standard.bool(forKey: hasSeenOnboardingKey)
    }

    static func finishSetup() async throws -> Bool {
        guard let transaction = MinibrainProfileBootstrap.pendingSetupTransaction else { return true }
        guard try await MinibrainProfileBootstrap.acknowledgeSetup(of: transaction) else { return false }
        setupFinished.send(completion: .finished)
        WindowStatesManager.applyProAutoRestoreDefaultIfUnset()
        return true
    }

    static func markSeen() {
        UserDefaults.standard.set(true, forKey: hasSeenOnboardingKey)
        WindowStatesManager.applyProAutoRestoreDefaultIfUnset()
    }
}

// MARK: - Presentation Coordinator

/// In-memory coordinator that ensures only one window presents the onboarding
/// per app launch. Prevents "open 2 windows → 2 onboarding sheets" problem.
@MainActor
final class AgentOnboardingPresentationCoordinator: ObservableObject {
    static let shared = AgentOnboardingPresentationCoordinator()

    private var presentedThisLaunch = false

    // Unlike the CE tour, a first-window claim lasts only until that host closes or leaves Setup.
    @Published private(set) var setup: (windowID: Int, model: SettingsWindowModel, focus: () -> Void)?
    var setupWindowID: Int? {
        setup?.windowID
    }

    @Published private(set) var isFinishing = false

    /// The Setup Wizard connects a provider and opens a project, so it is offered until either exists.
    enum Progress { case notStarted, started, finished }
    @Published private(set) var progress = Progress.started

    /// Nil means still being checked. It keeps the last answer, so the wizard never flashes in or out.
    func updateProgress(provider: Bool?, project: Bool?) {
        guard let provider, let project else { return }
        let next: Progress = provider && project ? .finished : provider || project ? .started : .notStarted
        if next == .finished { isWizardOpened = false }
        if next != progress { progress = next }
    }

    /// A wizard opened in Settings stays listed there until setup is finished or that window closes.
    private(set) var isWizardOpened = false

    func markWizardOpened(_ opened: Bool) {
        isWizardOpened = opened && progress != .finished
    }

    /// Only the wizard can finish a pending first launch, and provider discovery waits for that.
    var offersWizard: Bool {
        progress == .notStarted || AgentOnboardingGate.isSetupPending
    }

    private var hasExplicitDestination = false

    func noteExplicitDestination() {
        hasExplicitDestination = true
    }

    func claimSetup(
        windowID: Int, pending: Bool, visible: Bool, empty: Bool, intent: MainWindowOpenIntent?,
        busy: Bool, chooserDue: Bool, manual: Bool = false, focus: @escaping () -> Void = {}
    ) -> Bool {
        guard setupWindowID == nil, !isFinishing, visible, empty, !busy, !chooserDue else { return false }
        if !manual {
            guard pending, !hasExplicitDestination, intent == nil || intent == .empty else { return false }
        }
        // This selection belongs to the claim, not the saved page of the Settings window.
        setup = (windowID, SettingsWindowModel(selectedTab: .setupWizard), focus)
        return true
    }

    /// Consume requests even during handoff: never open a second wizard or steal composer focus.
    func routeSettings(_ page: SettingsTab?) -> Bool {
        guard let setup else { return false }
        if !isFinishing {
            setup.model.selectedTab = page ?? .setupWizard
            setup.focus()
        }
        return true
    }

    func finish(windowID: Int, acknowledge: () async throws -> Bool) async throws -> Bool {
        guard setupWindowID == windowID, !isFinishing else { return false }
        isFinishing = true
        defer { isFinishing = false }
        let saved = try await acknowledge()
        return saved && setupWindowID == windowID
    }

    func releaseSetup(windowID: Int) {
        guard setupWindowID == windowID else { return }
        setup = nil
    }

    /// Attempts to claim the presentation slot. Returns `true` exactly once per launch.
    func claimPresentationSlot() -> Bool {
        guard !presentedThisLaunch else { return false }
        presentedThisLaunch = true
        return true
    }
}
