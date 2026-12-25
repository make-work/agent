import SwiftUI

// MARK: - Content Root Shell

struct ContentRootShellView: View {
    @ObservedObject var viewModel: ContentViewModel
    @ObservedObject var workspaceApprovalManager: WorkspaceApprovalManager
    @Binding var showWorkspaceSwitchOverlay: Bool

    /// A workspace approval is only this window's business when it targets this
    /// window (or targets none). The manager is a process-wide singleton, so every
    /// consumer of its pending request must apply this same scope.
    private var presentedWorkspaceApprovalRequest: WorkspaceApprovalRequest? {
        guard let request = workspaceApprovalManager.pendingRequest,
              workspaceApprovalManager.isApprovalOverlayVisible,
              WorkspaceApprovalPresentationPolicy.shouldPresent(
                  targetWindowID: workspaceApprovalManager.presentedTargetWindowID,
                  inWindowID: viewModel.state.windowID
              )
        else { return nil }
        return request
    }

    var body: some View {
        ZStack {
            routedContent
                .blur(radius: showWorkspaceSwitchOverlay ? 6 : 0, opaque: false)
                .animation(.easeInOut(duration: 0.12), value: showWorkspaceSwitchOverlay)

            VStack {
                CodeStructureSettlementLimitNoticeBanner(server: viewModel.state.mcpServer)
                Spacer(minLength: 0)
            }
            .padding(16)
            .zIndex(997)

            if showWorkspaceSwitchOverlay {
                WorkspaceSwitchLoadingOverlay {
                    await viewModel.workspaceManager.cancelCurrentWorkspaceSwitchAndReturnToEmpty()
                }
                .zIndex(999)
            }

            // MCP Client Approval Overlay
            if viewModel.isMCPApprovalPresentedHere,
               let clientID = viewModel.state.mcpServer.pendingClientID,
               let generation = viewModel.state.mcpServer.pendingApprovalGeneration
            {
                MCPApprovalOverlayView(
                    clientID: clientID,
                    generation: generation,
                    executablePath: viewModel.state.mcpServer.pendingApprovalExecutablePath,
                    windowStatesManager: viewModel.windowStatesManager
                )
                .id(generation)
                .environmentObject(viewModel.state.mcpServer)
                .transition(.identity)
                .zIndex(1000)
            }

            // Workspace Operation Approval Overlay
            if let request = presentedWorkspaceApprovalRequest {
                WorkspaceApprovalOverlayView(
                    approvalManager: workspaceApprovalManager,
                    request: request,
                    respondingWindowID: viewModel.state.windowID
                )
                .id(request.id)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .zIndex(1001)
            }
        }
        .modifier(AgentRunningSessionTranscriptSheet(
            store: viewModel.state.agentModeViewModel.ui.runningSessionTranscript,
            windowID: viewModel.state.windowID
        ))
    }

    @ViewBuilder
    private var routedContent: some View {
        if viewModel.rootRoute == .workspaceEntry {
            WorkspaceEntryRootView(
                workspaceManager: viewModel.workspaceManager,
                windowID: viewModel.state.windowID,
                tab: $viewModel.workspaceEntryTab,
                onboardingViewModel: viewModel.onboardingViewModel,
                onCreateOnboardingViewModelIfNeeded: { viewModel.ensureOnboardingViewModel() },
                onContinueToMain: {
                    viewModel.continueFromOnboarding()
                }
            )
        } else {
            AgentModeView(
                windowState: viewModel.state,
                agentModeVM: viewModel.state.agentModeViewModel,
                promptManager: viewModel.promptManager
            )
        }
    }
}

/// Follows only its own notice: the per-window MCP model also changes with every tool call.
struct CodeStructureSettlementLimitNoticeBanner: View {
    let server: MCPServerViewModel
    @State private var notice: MCPServerViewModel.CodeStructureSettlementLimitNotice?

    var body: some View {
        ZStack {
            if let notice {
                content(notice)
            }
        }
        .onReceive(server.$codeStructureSettlementLimitNotice) { notice = $0 }
    }

    private func content(_ notice: MCPServerViewModel.CodeStructureSettlementLimitNotice) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title)
                    .font(.headline)
                Text(notice.message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: 720, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.orange.opacity(0.5), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(notice.title). \(notice.message)")
    }
}
