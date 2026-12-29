//
//  AgentOnboardingWizardViewModel.swift
//  RepoPrompt
//
//  Created by RepoPrompt on 2026-02-05.
//

import AppKit
import Combine
import Foundation
import RepoPromptDomainRuntime
import RepoPromptProcess

// MARK: - Onboarding Step

/// Identifies steps in the Agent Mode onboarding wizard.
/// Identifies steps in the Agent Mode onboarding wizard.
enum AgentOnboardingStep: String, CaseIterable, Identifiable {
    case welcome
    case agentModeIntro
    case contextBuilder
    case mcpSetup
    case providers
    case completion

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .welcome: "Welcome to RepoPrompt"
        case .agentModeIntro: "Agent Mode"
        case .contextBuilder: "Context Builder"
        case .mcpSetup: "MCP Server & Tools"
        case .providers: "CLI Providers"
        case .completion: "You're All Set"
        }
    }

    var subtitle: String {
        switch self {
        case .welcome: "Your AI-powered context workspace"
        case .agentModeIntro: "AI agents with full context"
        case .contextBuilder: "Smart context, automatically"
        case .mcpSetup: "Optional — only needed for external MCP clients"
        case .providers: "Connect your tools"
        case .completion: "Let's go!"
        }
    }

    var systemImage: String {
        switch self {
        case .welcome: "sparkles"
        case .agentModeIntro: "terminal"
        case .contextBuilder: "doc.text.magnifyingglass"
        case .mcpSetup: "server.rack"
        case .providers: "link.circle"
        case .completion: "checkmark.seal.fill"
        }
    }
}

// MARK: - Agent Onboarding Wizard ViewModel

@MainActor
final class AgentOnboardingWizardViewModel: ObservableObject {
    // MARK: - Published State

    @Published private(set) var steps: [AgentOnboardingStep] = []
    @Published var currentStepIndex: Int = 0
    /// Optional agent CLIs installed on this Mac. The provider step offers only these.
    @Published private(set) var installedProviders: Set<OptionalFeature> = []

    // Inline provider testing
    @Published var isLoadingClaudeCode = false
    @Published var isLoadingCodex = false
    @Published var isLoadingOpenCode = false
    @Published var isLoadingCursor = false
    @Published var isLoadingGrokBuild = false
    @Published var isLoadingDevin = false
    @Published var devinError: String?

    // MCP & CLI installers
    @Published var cliInstallStatus: CLIPathInstaller.InstallationStatus = .notInstalled
    @Published var claudeRPInstallStatus: CLIPathInstaller.InstallationStatus = .notInstalled
    @Published var installFeedback: String?
    @Published var installFeedbackIsError = false

    // MARK: - Dependencies

    private weak var apiSettingsViewModel: APISettingsViewModel?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Computed Properties

    var currentStep: AgentOnboardingStep? {
        guard currentStepIndex >= 0, currentStepIndex < steps.count else { return nil }
        return steps[currentStepIndex]
    }

    var progressText: String {
        guard !steps.isEmpty else { return "" }
        return "Step \(currentStepIndex + 1) of \(steps.count)"
    }

    var progressFraction: Double {
        guard steps.count > 1 else { return 0 }
        return Double(currentStepIndex) / Double(steps.count - 1)
    }

    var canGoBack: Bool {
        currentStepIndex > 0
    }

    var isLastStep: Bool {
        currentStepIndex == steps.count - 1
    }

    // MARK: - Initialization

    init(
        apiSettingsViewModel: APISettingsViewModel?
    ) {
        self.apiSettingsViewModel = apiSettingsViewModel

        rebuildSteps()
        setupSubscriptions()
    }

    // MARK: - Subscriptions

    private func setupSubscriptions() {
        // React to provider connection changes
        if let api = apiSettingsViewModel {
            api.featureSettings.optionalFeatureChanges.sink { [weak self] _ in
                self?.refreshProviderStatus()
            }.store(in: &cancellables)
            Publishers.MergeMany(
                api.$isClaudeCodeConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isCodexConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isOpenCodeConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isCursorConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isGrokBuildConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isAntigravityConnected.map { _ in () }.eraseToAnyPublisher(),
                api.$isAntigravityRuntimeInstalled.map { _ in () }.eraseToAnyPublisher(),
                api.$isTestingAntigravity.map { _ in () }.eraseToAnyPublisher(),
                api.$antigravityError.map { _ in () }.eraseToAnyPublisher(),
                api.$isOpenAIKeyValid.map { _ in () }.eraseToAnyPublisher()
            )
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshProviderStatus()
            }
            .store(in: &cancellables)
        }
    }

    // MARK: - Refresh

    /// The connection states below are read from the API settings, so changes there redraw the wizard here.
    private func refreshProviderStatus() {
        objectWillChange.send()
    }

    /// CE flow: welcome → agent mode → context builder → providers → mcp setup (optional) → completion
    private func rebuildSteps() {
        let previousStep = currentStep

        steps = [
            .welcome,
            .agentModeIntro,
            .contextBuilder,
            .providers,
            .mcpSetup,
            .completion
        ]

        // Preserve position if possible
        if let prev = previousStep, let idx = steps.firstIndex(of: prev) {
            currentStepIndex = idx
        } else if currentStepIndex >= steps.count {
            currentStepIndex = steps.count - 1
        }
    }

    // MARK: - Navigation

    /// Reset wizard to the first step.
    func resetToStart() {
        rebuildSteps()
        currentStepIndex = 0
    }

    func nextStep() {
        if currentStepIndex < steps.count - 1 {
            currentStepIndex += 1
        }
    }

    func previousStep() {
        if currentStepIndex > 0 {
            currentStepIndex -= 1
        }
    }

    func goToStep(_ step: AgentOnboardingStep) {
        if let index = steps.firstIndex(of: step) {
            currentStepIndex = index
        }
    }

    // MARK: - Inline Provider Testing

    var claudeCodeConnected: Bool {
        isConnected(.claudeCode, \.isClaudeCodeConnected)
    }

    var codexConnected: Bool {
        isConnected(.codex, \.isCodexConnected)
    }

    var openCodeConnected: Bool {
        isConnected(.openCode, \.isOpenCodeConnected)
    }

    var cursorConnected: Bool {
        isConnected(.cursor, \.isCursorConnected)
    }

    var grokBuildConnected: Bool {
        isConnected(.grokBuild, \.isGrokBuildConnected)
    }

    var devinConnected: Bool {
        isConnected(.devin, \.isDevinRuntimeInstalled)
    }

    func isEnabled(_ feature: OptionalFeature) -> Bool {
        apiSettingsViewModel?.isOn(feature) == true
    }

    private func isConnected(_ feature: OptionalFeature, _ flag: KeyPath<APISettingsViewModel, Bool>) -> Bool {
        apiSettingsViewModel.map { $0.isOn(feature) && $0[keyPath: flag] } ?? false
    }

    private static let optionalCLIs: Set<OptionalFeature> = [.openCode, .cursor, .devin, .grokBuild]

    var hasDisabledCLIs: Bool {
        Self.optionalCLIs.union([.codex, .claudeCode, .antigravity]).contains { !isEnabled($0) }
    }

    var enabledCandidates: Set<OptionalFeature> {
        Self.optionalCLIs.filter { isEnabled($0) }
    }

    func findInstalledProviders() async {
        let candidates = enabledCandidates
        installedProviders.formIntersection(candidates)
        guard !candidates.isEmpty else { return }
        let environment = await CLIEnvironmentCache.shared.environment(enableLogging: false)
        guard !Task.isCancelled, candidates == enabledCandidates else { return }
        let found = await Task.detached(priority: .utility) {
            Self.installedProviders(environment: environment, candidates: candidates)
        }.value
        guard !Task.isCancelled else { return }
        installedProviders = found.intersection(enabledCandidates)
    }

    nonisolated static func installedProviders(
        environment: [String: String],
        additionalPaths: [String]? = nil,
        candidates: Set<OptionalFeature>? = nil
    ) -> Set<OptionalFeature> {
        let profiles: [OptionalFeature: CLILaunchProfile] = [
            .openCode: CLILaunchProfiles.openCode,
            .cursor: CLILaunchProfiles.cursor,
            .devin: CLILaunchProfiles.devin,
            .grokBuild: CLILaunchProfiles.grokBuild
        ]
        return Set(profiles.filter {
            candidates?.contains($0.key) != false && $0.value.installedCommand(environment: environment, additionalPaths: additionalPaths) != nil
        }.keys)
    }

    var antigravityConnected: Bool {
        isConnected(.antigravity, \.isAntigravityConnected)
    }

    var antigravitySetupHint: String {
        apiSettingsViewModel?.isAntigravityRuntimeInstalled == true
            ? "Installed · check Google sign-in"
            : "Install and sign in with agy"
    }

    var isTestingAntigravity: Bool {
        apiSettingsViewModel?.isTestingAntigravity ?? false
    }

    var antigravityError: String? {
        apiSettingsViewModel?.antigravityError
    }

    func testAntigravity() {
        Task {
            guard isEnabled(.antigravity) else { return }
            await apiSettingsViewModel?.testAntigravityConnection()
            refreshProviderStatus()
        }
    }

    var claudeCodeError: String? {
        apiSettingsViewModel?.claudeCodeError
    }

    var codexError: String? {
        apiSettingsViewModel?.codexError
    }

    var openCodeError: String? {
        apiSettingsViewModel?.openCodeError
    }

    var cursorError: String? {
        apiSettingsViewModel?.cursorError
    }

    var grokBuildError: String? {
        apiSettingsViewModel?.grokBuildError
    }

    func testClaudeCode() {
        isLoadingClaudeCode = true
        Task {
            do {
                if isEnabled(.claudeCode) { _ = try await apiSettingsViewModel?.testClaudeCodeConnection() }
            } catch {
                // Error state is set on apiSettingsViewModel
            }
            isLoadingClaudeCode = false
            refreshProviderStatus()
        }
    }

    func testCodex() {
        isLoadingCodex = true
        Task {
            do {
                if isEnabled(.codex) { _ = try await apiSettingsViewModel?.testCodexConnection() }
            } catch {
                // Error state is set on apiSettingsViewModel
            }
            isLoadingCodex = false
            refreshProviderStatus()
        }
    }

    func testOpenCode() {
        isLoadingOpenCode = true
        Task {
            do {
                if isEnabled(.openCode) { _ = try await apiSettingsViewModel?.testOpenCodeConnection() }
            } catch {
                // Error state is set on apiSettingsViewModel
            }
            isLoadingOpenCode = false
            refreshProviderStatus()
        }
    }

    func testCursor() {
        isLoadingCursor = true
        Task {
            do {
                if isEnabled(.cursor) { _ = try await apiSettingsViewModel?.testCursorConnection() }
            } catch {
                // Error state is set on apiSettingsViewModel
            }
            isLoadingCursor = false
            refreshProviderStatus()
        }
    }

    func testGrokBuild() {
        isLoadingGrokBuild = true
        Task {
            do {
                if isEnabled(.grokBuild) { _ = try await apiSettingsViewModel?.testGrokBuildConnection() }
            } catch {
                // Error state is set on apiSettingsViewModel
            }
            isLoadingGrokBuild = false
            refreshProviderStatus()
        }
    }

    /// Devin signs in by itself, so being installed and switched on is being connected.
    func connectDevin() {
        isLoadingDevin = true
        devinError = nil
        Task {
            do {
                if isEnabled(.devin) { try await apiSettingsViewModel?.connectDevin() }
            } catch {
                devinError = error.localizedDescription
            }
            isLoadingDevin = false
            refreshProviderStatus()
        }
    }

    // MARK: - MCP & CLI Installers

    func refreshInstallStatuses() {
        cliInstallStatus = MCPIntegrationHelper.cliPathInstallStatus()
        claudeRPInstallStatus = CLIPathInstaller.checkClaudeRPStatus()
    }

    func installMCPServer(in client: String) {
        switch client {
        case "Cursor":
            showInstallResult("Cursor configured") { try MCPIntegrationHelper.installInCursor() }
        case "VS Code":
            showInstallResult("VS Code configured") { try MCPIntegrationHelper.installInVSCode() }
        case "Codex CLI":
            Task { @MainActor in
                let result = await MCPIntegrationHelper.installInCodex()
                showInstallFeedback(
                    result.success
                        ? (result.wasAlreadyPresent ? "Codex already configured" : "Codex configured")
                        : (result.errorMessage ?? "Codex config failed"),
                    isError: !result.success
                )
            }
        case "OpenCode":
            let result = MCPIntegrationHelper.installInOpenCode()
            showInstallFeedback(result.success ? (result.wasAlreadyPresent ? "OpenCode already configured" : "OpenCode configured") : "OpenCode config failed", isError: !result.success)
        case "Claude Desktop":
            let success = MCPIntegrationHelper.installInClaude()
            showInstallFeedback(success ? "Claude Desktop configured" : "Claude Desktop not found", isError: !success)
        case "Claude Code":
            Task {
                let result = await MCPIntegrationHelper.installInClaudeCode(workspacePath: nil)
                if result.success {
                    showInstallFeedback("Claude Code configured")
                } else {
                    showInstallFeedback(result.errorMessage ?? "Claude Code install failed", isError: true)
                }
            }
        default:
            return
        }
    }

    private func showInstallResult(_ success: String, of action: () throws -> Void) {
        do {
            try action()
            showInstallFeedback(success)
        } catch {
            showInstallFeedback(error.localizedDescription, isError: true)
        }
    }

    func installCLI() {
        Task {
            do {
                try await MCPIntegrationHelper.installCLIToPath()
                refreshInstallStatuses()
                showInstallFeedback("\(MCPIntegrationHelper.cliCommandName) installed")
            } catch {
                showInstallFeedback("Install failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func installClaudeRP() {
        guard let name = CLIPathInstaller.claudeRPCommandName else { return }
        Task {
            do {
                try await CLIPathInstaller.installClaudeRP()
                refreshInstallStatuses()
                showInstallFeedback("\(name) installed")
            } catch {
                showInstallFeedback("Install failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func installGlobalSkills() {
        let count = MCPIntegrationHelper.installAgentsSkills(useCLIVariant: false)
        showInstallFeedback(count > 0 ? "Skills installed to ~/.agents/skills" : "Install failed", isError: count == 0)
    }

    func installCodexSkills() {
        let count = MCPIntegrationHelper.installCodexCommands(useCLIVariant: false)
        showInstallFeedback(count > 0 ? "Codex skills installed" : "Install failed", isError: count == 0)
    }

    func showInstallFeedbackPublic(_ message: String, isError: Bool = false) {
        showInstallFeedback(message, isError: isError)
    }

    private func showInstallFeedback(_ message: String, isError: Bool = false) {
        installFeedback = message
        installFeedbackIsError = isError
        // Auto-dismiss after 3 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.installFeedback == message {
                self?.installFeedback = nil
            }
        }
    }

    // MARK: - Deep-Link Helpers

    func openCLIProviders(windowID: Int? = nil) {
        var userInfo: [String: Any] = [:]
        if let id = windowID { userInfo["windowID"] = id }
        NotificationCenter.default.post(name: .showCLIProvidersTab, object: nil, userInfo: userInfo)
    }

    func openMCPSettings(windowID: Int? = nil) {
        var userInfo: [String: Any] = [:]
        if let id = windowID { userInfo["windowID"] = id }
        NotificationCenter.default.post(name: .showMCPSettingsTab, object: nil, userInfo: userInfo)
    }

    func openContextBuilderSettings(windowID: Int? = nil) {
        var userInfo: [String: Any] = [:]
        if let id = windowID { userInfo["windowID"] = id }
        NotificationCenter.default.post(name: .showContextBuilderSettingsTab, object: nil, userInfo: userInfo)
    }

    func openUpdatesSettings(windowID: Int? = nil) {
        var userInfo: [String: Any] = [:]
        if let id = windowID { userInfo["windowID"] = id }
        NotificationCenter.default.post(name: .showLicenseUpdatesTab, object: nil, userInfo: userInfo)
    }

    func openDocsPage() {
        if let url = URL(string: "https://repoprompt.com/docs") {
            NSWorkspace.shared.open(url)
        }
    }

    func openWorkflowDocs() {
        if let url = URL(string: "https://repoprompt.com/docs#s=workflows") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Completion

    func markOnboardingSeen() {
        AgentOnboardingGate.markSeen()
    }
}
