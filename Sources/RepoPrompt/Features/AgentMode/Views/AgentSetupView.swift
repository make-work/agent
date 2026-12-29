import Combine
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import SwiftUI

/// Settings cannot leave Setup or open a workspace. Only the main window passes these actions.
struct AgentSetupView: View {
    typealias FirstLaunch = @MainActor (AgentSetupTarget?) async throws -> Void

    @ObservedObject private var apiSettingsVM: APISettingsViewModel
    @ObservedObject private var mcpServer: MCPServerViewModel
    @ObservedObject private var fence: CodexManagedSessionFence
    private let windowID: Int
    let onNavigate: (SettingsTab) -> Void
    let firstLaunch: FirstLaunch?
    @StateObject private var direct = AgentProviderPermissionsSettingsViewModel()
    @StateObject private var subagents = AgentSubagentPermissionsSettingsViewModel()
    @AppStorage(DelegationScopeRuntime.autoApproveAllRequestsKey) private var storedOverseerChoice: Bool?
    private var overseer: Bool {
        storedOverseerChoice ?? DelegationScopeRuntime.autoApproveAllRequestsDefault
    }

    @AppStorage(AgentModeViewModel.lastUsedAgentKey) private var preferred = AgentProviderKind.claudeCode.rawValue
    @State private var selection: AgentProviderKind?
    @State private var savedModels = AgentModeViewModel.lastUsedModels()
    @State private var resolved: (request: ModelRequest, model: AgentModelCatalog.NormalizedAgentSelection, title: String)?
    @State private var leaving = false
    @State private var error: String?

    init(apiSettingsVM: APISettingsViewModel, mcpServer: MCPServerViewModel, windowID: Int, onNavigate: @escaping (SettingsTab) -> Void) {
        self.init(apiSettingsVM: apiSettingsVM, mcpServer: mcpServer, windowID: windowID, onNavigate: onNavigate, firstLaunch: nil)
    }

    init(
        apiSettingsVM: APISettingsViewModel, mcpServer: MCPServerViewModel, windowID: Int,
        onNavigate: @escaping (SettingsTab) -> Void, firstLaunch: FirstLaunch?
    ) {
        self.apiSettingsVM = apiSettingsVM
        self.mcpServer = mcpServer
        fence = apiSettingsVM.codexSessionFence
        self.windowID = windowID
        self.onNavigate = onNavigate
        self.firstLaunch = firstLaunch
    }

    private struct ModelRequest: Equatable {
        let agent: AgentProviderKind
        let savedModel: String?
        let availability: AgentModelCatalog.AvailabilityContext
        let codexModels: [CodexAppServerClient.RemoteModel]
        let revision: UInt64
    }

    var body: some View {
        // Observe the same owner as Providers. Returning from sign-in or a test needs no second probe.
        let ready = apiSettingsVM.setupProviders
        let agent = selection ?? ready.first { $0.rawValue == preferred } ?? ready.first ?? .codexExec
        let request = ready.contains(agent) ? ModelRequest(
            agent: agent, savedModel: savedModels[agent.rawValue], availability: apiSettingsVM.agentAvailability,
            codexModels: apiSettingsVM.availableCodexModels,
            revision: apiSettingsVM.cliConnectionRevisions[agent, default: 0]
        ) : nil
        let current = resolved?.request == request ? resolved : nil
        Form {
            Section {
                if ready.count > 1 || (!ready.isEmpty && !ready.contains(agent)) {
                    Picker("Agent provider", selection: Binding(get: { agent }, set: { selection = $0 })) {
                        if !ready.contains(agent) {
                            Text("\(agent.displayName) · Unavailable").tag(agent)
                        }
                        ForEach(ready, id: \.self) { Text($0.displayName).tag($0) }
                    }
                }
                if request == nil {
                    Text(apiSettingsVM.isCodexExecutableUnavailable ? "Set up an agent in Providers." : "In Providers, choose Sign in… for Codex or connect another agent.")
                    Text("An API key alone isn’t enough. Test connection… may use your allowance or incur charges.").foregroundStyle(.secondary)
                }
                HStack {
                    if request == nil {
                        Button("Open Providers…") { onNavigate(.cliProviders) }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Manage providers…") { onNavigate(.cliProviders) }.buttonStyle(.link)
                    }
                    Button("API keys…") { onNavigate(.apiGeneral) }.buttonStyle(.link)
                }
                if let firstLaunch, let current, let target = apiSettingsVM.setupTarget(for: current.model),
                   target.savedModel == current.request.savedModel
                {
                    LabeledContent("Choose a project or an empty folder.") {
                        Button("Open folder…") { leave { try await firstLaunch(target) } }.buttonStyle(.borderedProminent)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            } header: {
                Text(firstLaunch == nil ? "Setup Wizard" : "Welcome to minibrain Agent").font(.title2.bold())
            }
            Section("Your defaults") {
                LabeledContent("Default Models") {
                    Text(current.map { "\(agent.displayName) · \($0.title)" } ?? (request == nil ? "Choose after connecting" : "Checking…"))
                    Button("Review") { onNavigate(.agentModels) }.accessibilityLabel("Review default models")
                }
                LabeledContent("Permissions") {
                    Text("\(agent.displayName) · \(direct.directPermissionSummary(for: agent.providerBindingID).levelTitle)")
                    Button("Review") { onNavigate(.agentPermissions) }.accessibilityLabel("Review permissions")
                }
                Text("Subagents: \(subagents.globalPolicy.displayName). \(overseer ? "Overseers have full access." : "Overseers need approval for broader access.")")
                AgentFullAccessReviewButton(apiSettingsVM: apiSettingsVM)
            }
            Section { AgentsMapConnectionSection() }
            Section("Optional connections") {
                Button("MCP Server · \(mcpServer.windowToolsEnabled ? (mcpServer.isRunning ? "Active" : "Waiting") : "Off in this window")") { onNavigate(.mcp) }
                if let gateway = SettingsProviderRuntimeAccess.current?.remoteGatewayController {
                    SetupRemote(gateway: gateway, review: { onNavigate(.remote) })
                } else {
                    Text("Remote Access · Unavailable")
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            if let firstLaunch {
                HStack {
                    Button("Set up later") { leave { try await firstLaunch(nil) } }
                    Text("Return from Help or Settings.").foregroundStyle(.secondary)
                    Spacer()
                    if leaving {
                        ProgressView().controlSize(.small)
                    }
                }.padding().background(.bar)
            }
        }
        .disabled(leaving)
        .onChange(of: windowID) { _, _ in selection = nil }
        .onAppear { savedModels = AgentModeViewModel.lastUsedModels() }
        .onReceive(
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                .map { _ in AgentModeViewModel.lastUsedModels() }.removeDuplicates().receive(on: RunLoop.main)
        ) { savedModels = $0 }
        .task(id: request) {
            guard let request else {
                resolved = nil
                return
            }
            let (model, title) = await Task.detached(priority: .userInitiated) {
                let model = AgentModeViewModel.freshComposerSelection(
                    availability: request.availability, codexDynamicModels: request.codexModels, preferredAgent: request.agent
                )
                let title = AgentModelCatalog.displayName(
                    for: model.modelRaw, agentKind: model.agent, availability: request.availability, codexDynamicModels: request.codexModels
                )
                return (model, title)
            }.value
            guard !Task.isCancelled, model.agent == request.agent else { return }
            resolved = (request, model, title)
        }
    }

    private func leave(_ action: @escaping @MainActor () async throws -> Void) {
        guard !leaving else { return }
        leaving = true
        error = nil
        Task {
            defer { leaving = false }
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }
}

private struct SetupRemote: View {
    @ObservedObject var gateway: RemoteGatewayController
    let review: () -> Void
    var body: some View {
        Button("Remote Access · \(gateway.isEnabled ? (gateway.isPhoneConnected ? "Connected" : "On") : "Off")", action: review)
    }
}
