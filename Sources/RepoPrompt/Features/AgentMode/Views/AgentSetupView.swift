import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import SwiftUI

struct AgentSetupView: View {
    typealias FirstLaunch = @MainActor (AgentSetupTarget?) async throws -> Void

    @ObservedObject private var apiSettingsVM: APISettingsViewModel
    @ObservedObject private var fence: CodexManagedSessionFence
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @Environment(\.openURL) private var openURL
    let firstLaunch: FirstLaunch?
    let openProject: @MainActor () async throws -> Void
    let onNavigate: (SettingsTab) -> Void

    @AppStorage(AgentModeViewModel.lastUsedAgentKey) private var preferred: String?
    @State private var selection: AgentProviderKind?
    @State private var action: Task<Void, Never>?
    @State private var error: String?

    init(
        apiSettingsVM: APISettingsViewModel, firstLaunch: FirstLaunch? = nil,
        openProject: @escaping @MainActor () async throws -> Void, onNavigate: @escaping (SettingsTab) -> Void
    ) {
        self.apiSettingsVM = apiSettingsVM
        fence = apiSettingsVM.codexSessionFence
        self.firstLaunch = firstLaunch
        self.openProject = openProject
        self.onNavigate = onNavigate
    }

    var body: some View {
        let ready = apiSettingsVM.setupProviders
        let agent = selection ?? ready.first { $0.rawValue == preferred } ?? ready.first
        let connected = agent.map { ready.contains($0) } == true
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text("Start your first chat")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 26, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                step(1, "Connect a provider", complete: connected) {
                    providerChoice(ready, agent: agent)
                }
                step(2, connected ? "Choose a project" : "Project folder", waiting: !connected) {
                    if connected, let agent {
                        Text(firstLaunch == nil ? "Opens the project in its own window." : "Choose an existing or empty folder for a new chat.")
                            .foregroundStyle(.secondary)
                        Button("Open Folder…") { chooseProject(agent: agent) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }
                Divider()
                Button { onNavigate(.agentsMap) } label: {
                    Label("minibrain Map", systemImage: "map")
                }
                .buttonStyle(.link)
                if let firstLaunch {
                    Button("Set Up Later") { perform { try await firstLaunch(nil) } }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 540, alignment: .leading)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .disabled(action != nil)
        .onDisappear {
            // A successful launch handoff itself removes the page before acknowledgement.
            if firstLaunch == nil { action?.cancel() }
        }
    }

    private func chooseProject(agent: AgentProviderKind) {
        guard let firstLaunch else {
            perform(openProject)
            return
        }
        // Resolve the fresh composer only on click, never from an active project's tab.
        let availability = apiSettingsVM.agentAvailability
        let models = apiSettingsVM.availableCodexModels
        let revision = apiSettingsVM.cliConnectionRevisions[agent, default: 0]
        let saved = AgentModeViewModel.lastUsedModels()[agent.rawValue]
        perform {
            let model = await Task.detached(priority: .userInitiated) {
                AgentModeViewModel.freshComposerSelection(availability: availability, codexDynamicModels: models, preferredAgent: agent)
            }.value
            guard model.agent == agent, apiSettingsVM.cliConnectionRevisions[agent, default: 0] == revision,
                  let target = apiSettingsVM.setupTarget(for: model), target.savedModel == saved
            else {
                throw ContentViewModel.SetupHandoffFailure.changed
            }
            try await firstLaunch(target)
        }
    }

    private func step(
        _ number: Int, _ title: String, complete: Bool = false, waiting: Bool = false, @ViewBuilder content: () -> some View
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: complete ? "checkmark.circle.fill" : "\(number).circle")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .medium))
                .foregroundStyle(waiting ? Color.secondary : Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17, weight: .semibold))
                    .foregroundStyle(waiting ? Color.secondary : Color.primary)
                    .accessibilityLabel("Step \(number) of 2: \(title)")
                    .accessibilityValue(complete ? "Completed" : waiting ? "Waiting" : "Current")
                    .accessibilityAddTraits(.isHeader)
                content()
            }
        }
    }

    @ViewBuilder
    private func providerChoice(_ ready: [AgentProviderKind], agent: AgentProviderKind?) -> some View {
        if let agent, !ready.isEmpty {
            if firstLaunch != nil, ready.count > 1 || !ready.contains(agent) {
                Picker("Provider", selection: Binding(get: { agent }, set: { selection = $0 })) {
                    if !ready.contains(agent) { Text("\(agent.displayName) · Unavailable").tag(agent) }
                    ForEach(ready, id: \.self) { Text($0.displayName).tag($0) }
                }
            } else {
                Text(ready.map(\.displayName).formatted(.list(type: .and)))
            }
        } else if apiSettingsVM.codexManagedLoginFlow != nil {
            ProgressView("Signing in to Codex…").controlSize(.small)
            if apiSettingsVM.setupSignInTask != nil {
                Button("Cancel") { apiSettingsVM.setupSignInTask?.cancel() }
                    .accessibilityLabel("Cancel sign-in")
            }
        } else if apiSettingsVM.isCodexExecutableUnavailable {
            Text("Codex is unavailable. Review it or choose another provider.")
        } else if !apiSettingsVM.canAttemptCodexManagedLogin {
            ProgressView(fence.isLogoutInProgress ? "Signing out…" : "Checking Codex…").controlSize(.small)
        } else {
            if apiSettingsVM.codexError != nil { Text("Codex couldn’t sign in. Try again or review Providers.") }
            Button("Sign In with ChatGPT") {
                signIn { [openURL] url in openURL(url) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        if ready.isEmpty, apiSettingsVM.isCodexExecutableUnavailable {
            Button("Open Providers…") { onNavigate(.cliProviders) }.buttonStyle(.borderedProminent)
        } else {
            Button(ready.isEmpty ? "Other Providers…" : "Manage Providers…") { onNavigate(.cliProviders) }
                .buttonStyle(.link)
        }
    }

    func signIn(openURL: @escaping APISettingsViewModel.CodexLoginURLHandler) {
        // Retain only the caller's cancellation handle. Providers owns login state across panes.
        guard apiSettingsVM.setupSignInTask == nil else { return }
        apiSettingsVM.setupSignInTask = Task { [apiSettingsVM] in
            defer { apiSettingsVM.setupSignInTask = nil }
            guard !Task.isCancelled, apiSettingsVM.canAttemptCodexManagedLogin, apiSettingsVM.setupProviders.isEmpty else { return }
            // The shared owner publishes errors as well as successful connections.
            _ = try? await apiSettingsVM.startCodexManagedChatgptLogin { [weak apiSettingsVM] url in
                guard apiSettingsVM?.setupSignInTask?.isCancelled == false else { return }
                openURL(url)
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard action == nil else { return }
        error = nil
        action = Task {
            defer { action = nil }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
