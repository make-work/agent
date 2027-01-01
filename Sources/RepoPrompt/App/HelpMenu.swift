import SwiftUI

struct HelpMenu: View {
    @ObservedObject private var presentation = AgentOnboardingPresentationCoordinator.shared

    var body: some View {
        Group {
            Link(
                "What's New",
                destination: URL(string: "https://repoprompt.com/docs#s=changelog")!
            )

            if !AgentOnboardingGate.usesAgentSetup || presentation.progress == .notStarted {
                Button(AgentOnboardingGate.usesAgentSetup ? "Setup Wizard…" : "Setup Guide…") {
                    MCPBackgroundModeCoordinator.shared.showSetupGuide()
                }
            }

            Link(
                "Getting Started",
                destination: URL(string: "https://youtube.com/playlist?list=PLFg9suyZ1OnIKYyoCbAGBaFB-QOAk1nSq&si=hiUSja9eTRWeB26j")!
            )

            Link(
                "Documentation",
                destination: URL(string: "https://repoprompt.com/docs#s=getting-started")!
            )

            Link(
                "Repo Prompt",
                destination: URL(string: "https://repoprompt.com")!
            )

            Link(
                "Discord Community",
                destination: URL(string: "https://discord.gg/NtbFDAJPGM")!
            )
        }
    }
}
